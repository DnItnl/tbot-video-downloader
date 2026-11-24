import config.{type WorkerConfig}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/string
import mailbox
import shellout
import simplifile

pub type Failure {
  Busy
  TimedOut
  Unsupported
  Unavailable
  NoFile
  Unknown
}

pub type Outcome {
  Done(id: String, download: DownloadFile, accepted: Subject(Nil))
  Failed(id: String, reason: Failure)
}

pub type DownloadFile {
  DownloadFile(path: String, directory: String)
}

pub type Message {
  Download(
    id: String,
    url: String,
    reply_to: Subject(Outcome),
    deadline_ms: Int,
  )
  JobExited(process.Down)
}

type Job {
  Job(id: String, url: String, reply_to: Subject(Outcome), deadline_ms: Int)
}

type State {
  State(cfg: WorkerConfig, active: Dict(Monitor, Job), queue: List(Job))
}

pub fn supervised(name: process.Name(Message), cfg: WorkerConfig) {
  supervision.worker(fn() { start(name, cfg) })
}

pub fn request(
  jobs: Subject(Message),
  id: String,
  url: String,
  timeout_ms: Int,
) -> Result(DownloadFile, Failure) {
  let reply_to = process.new_subject()
  let job =
    Download(
      id:,
      url:,
      reply_to:,
      deadline_ms: monotonic_ms(Millisecond) + timeout_ms,
    )
  use owner <- result.try(
    mailbox.send(jobs, job) |> result.replace_error(Unknown),
  )
  let monitor = process.monitor(owner)
  let selector =
    process.new_selector()
    |> process.select_map(reply_to, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Unknown) })
  let reply = process.selector_receive(selector, timeout_ms)
  process.demonitor_process(monitor)
  case reply {
    Ok(Ok(Done(_, download, accepted))) -> {
      process.send(accepted, Nil)
      Ok(download)
    }
    Ok(Ok(Failed(_, reason))) | Ok(Error(reason)) -> Error(reason)
    Error(_) -> Error(TimedOut)
  }
}

fn start(name: process.Name(Message), cfg: WorkerConfig) {
  actor.new_with_initialiser(1000, fn(subject) {
    let selector =
      process.new_selector()
      |> process.select(subject)
      |> process.select_monitors(JobExited)
    State(cfg:, active: dict.new(), queue: [])
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(handle_message)
  |> actor.named(name)
  |> actor.start
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Download(id, url, reply_to, deadline_ms) -> {
      let job = Job(id:, url:, reply_to:, deadline_ms:)
      let has_slot = dict.size(state.active) < state.cfg.max_active
      let has_room = list.length(state.queue) < state.cfg.max_queue
      case has_slot, has_room {
        True, _ -> actor.continue(start_job(state, job))
        False, True ->
          actor.continue(State(..state, queue: list.append(state.queue, [job])))
        False, False -> {
          actor.send(job.reply_to, Failed(job.id, Busy))
          actor.continue(state)
        }
      }
    }
    JobExited(process.ProcessDown(monitor, _, reason)) ->
      actor.continue(finish_job(state, monitor, reason))
    JobExited(process.PortDown(..)) -> actor.continue(state)
  }
}

fn start_job(state: State, job: Job) -> State {
  let cfg = state.cfg
  let #(_, monitor) = spawn_monitor(fn() { run_job(cfg, job) })
  State(..state, active: dict.insert(state.active, monitor, job))
}

fn finish_job(
  state: State,
  monitor: Monitor,
  reason: process.ExitReason,
) -> State {
  case dict.get(state.active, monitor) {
    Error(_) -> state
    Ok(job) -> {
      case reason {
        process.Normal -> Nil
        _ -> {
          let _ = simplifile.delete(job_directory(state.cfg, job.id))
          process.send(job.reply_to, Failed(job.id, Unknown))
        }
      }

      let state = State(..state, active: dict.delete(state.active, monitor))
      case state.queue {
        [] -> state
        [next, ..rest] -> start_job(State(..state, queue: rest), next)
      }
    }
  }
}

fn run_job(cfg: WorkerConfig, job: Job) -> Nil {
  let directory = job_directory(cfg, job.id)
  let outcome = case monotonic_ms(Millisecond) < job.deadline_ms {
    True -> download(cfg, job, directory)
    False -> Error(TimedOut)
  }
  case outcome {
    Ok(path) -> {
      let accepted = process.new_subject()
      process.send(
        job.reply_to,
        Done(job.id, DownloadFile(path:, directory:), accepted),
      )
      // Until the caller accepts ownership, this process owns the entire directory.
      case process.receive(accepted, 1000) {
        Ok(_) -> Nil
        Error(_) -> {
          let _ = simplifile.delete(directory)
          Nil
        }
      }
    }
    Error(reason) -> {
      let _ = simplifile.delete(directory)
      process.send(job.reply_to, Failed(job.id, reason))
    }
  }
}

fn job_directory(cfg: WorkerConfig, id: String) -> String {
  cfg.download_dir <> "/" <> id
}

fn download(
  cfg: WorkerConfig,
  job: Job,
  directory: String,
) -> Result(String, Failure) {
  use _ <- result.try(
    simplifile.create_directory_all(directory) |> result.replace_error(Unknown),
  )
  let output_template = string.replace(directory, "%", "%%") <> "/video.%(ext)s"
  let args = [
    "--kill-after=10",
    int.to_string(cfg.download_timeout_seconds),
    "yt-dlp",
    "--ignore-config",
    "--no-playlist",
    "--playlist-items",
    "1",
    "--no-warnings",
    "--no-mtime",
    "--format-sort",
    "vcodec:h264,acodec:aac",
    "--recode-video",
    "mp4",
    "--max-filesize",
    cfg.max_filesize,
    "--socket-timeout",
    "30",
    "-o",
    output_template,
    "--print",
    "after_move:download_path=%(filepath)s",
    "--",
    job.url,
  ]
  case
    shellout.command(run: "timeout", with: args, in: ".", opt: [
      shellout.SetEnvironment([#("TELEGRAM_BOT_TOKEN", "")]),
    ])
  {
    Ok(output) -> downloaded_path(output)
    Error(#(124, _)) | Error(#(137, _)) -> Error(TimedOut)
    Error(#(_, message)) -> {
      io.println_error("yt-dlp failed for " <> job.id)
      Error(classify(message))
    }
  }
}

fn downloaded_path(output: String) -> Result(String, Failure) {
  output
  |> string.split("\n")
  |> list.filter_map(fn(line) {
    case string.split_once(line, "download_path=") {
      Ok(#("", path)) if path != "" -> Ok(path)
      _ -> Error(Nil)
    }
  })
  |> list.last
  |> result.replace_error(NoFile)
}

pub fn classify(message: String) -> Failure {
  let text = string.lowercase(message)
  case
    mentions(text, ["unsupported url"]),
    mentions(text, [
      "http error 4",
      "unavailable",
      "not available",
      "private video",
    ])
  {
    True, _ -> Unsupported
    _, True -> Unavailable
    _, _ -> Unknown
  }
}

fn mentions(text: String, patterns: List(String)) -> Bool {
  list.any(patterns, string.contains(text, _))
}

@external(erlang, "erlang", "spawn_monitor")
fn spawn_monitor(run: fn() -> Nil) -> #(Pid, Monitor)

type TimeUnit {
  Millisecond
}

@external(erlang, "erlang", "monotonic_time")
fn monotonic_ms(unit: TimeUnit) -> Int
