import bot
import config
import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/http/response
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/string
import gleeunit
import simplifile
import telega/client
import telega/router
import telega/testing/context
import telega/testing/factory
import telega/testing/mock
import tracker
import worker

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn config_defaults_test() {
  let assert Ok(settings) =
    config.parse(fn(name) {
      case name {
        "TELEGRAM_BOT_TOKEN" -> Ok("test-token")
        "MAX_QUEUE" -> Ok("")
        _ -> Error(Nil)
      }
    })
  assert settings
    == config.Config(
      telegram_token: "test-token",
      reply_timeout_ms: 300_000,
      health_port: None,
      worker: config.WorkerConfig("downloads", 3, 20, 120, "50M"),
      janitor: config.JanitorConfig("downloads", 30),
    )
}

pub fn health_port_config_test() {
  let settings = fn(port) {
    config.parse(fn(name) {
      case name {
        "TELEGRAM_BOT_TOKEN" -> Ok("test-token")
        "HEALTH_PORT" -> Ok(port)
        _ -> Error(Nil)
      }
    })
  }
  let assert Ok(cfg) = settings("7860")
  assert cfg.health_port == Some(7860)
  assert settings("65536") == Error(config.InvalidHealthPort)
}

pub fn config_rejects_missing_token_and_invalid_ttl_test() {
  assert config.parse(fn(_) { Ok("") })
    == Error(config.MissingVariable("TELEGRAM_BOT_TOKEN"))
  assert config.parse(fn(name) {
      case name {
        "TELEGRAM_BOT_TOKEN" -> Ok("test-token")
        "FILE_TTL_MINUTES" -> Ok("0")
        _ -> Error(Nil)
      }
    })
    == Error(config.InvalidPositiveInteger("FILE_TTL_MINUTES"))
}

pub fn classify_failures_test() {
  assert worker.classify("ERROR: Unsupported URL") == worker.Unsupported
  assert worker.classify("HTTP Error 403") == worker.Unavailable
  assert worker.classify("Private video") == worker.Unavailable
  assert worker.classify("Connection reset") == worker.Unknown
}

pub fn video_link_test() {
  assert bot.video_link(" https://example.com/watch?v=1 ")
    == Ok("https://example.com/watch?v=1")
  assert bot.video_link("https://example.com some text") == Error(Nil)
  assert bot.video_link("file:///tmp/video") == Error(Nil)
  assert bot.video_link("https://") == Error(Nil)
}

pub fn tracker_acquire_and_release_test() {
  use subject <- with_tracker(5000)
  let assert Ok(first) = tracker.acquire(subject, 7)
  assert tracker.acquire(subject, 7) == Error(tracker.AlreadyActive)
  let assert Ok(_) = tracker.acquire(subject, 8)
  tracker.release(subject, first)
  let assert Ok(second) = tracker.acquire(subject, 7)
  tracker.release(subject, first)
  assert tracker.acquire(subject, 7) == Error(tracker.AlreadyActive)
  tracker.release(subject, second)
  assert tracker.acquire(subject, 7) |> is_ok
}

pub fn tracker_expiry_test() {
  use subject <- with_tracker(25)
  let assert Ok(first) = tracker.acquire(subject, 7)
  tracker.wait_until_idle(subject, 500)
  let assert Ok(second) = tracker.acquire(subject, 7)
  assert first != second
}

pub fn start_command_test() {
  let incoming = factory.command_update(command: "start")
  let #(api_client, calls) = mock.message_client()
  let deps =
    bot.Dependencies(process.new_subject(), process.new_subject(), 1000)
  let assert Ok(_) = route(incoming, deps, api_client)
  let call =
    mock.assert_called_with_body(
      calls,
      "sendMessage",
      "Send one video link in a separate message.\\n\\nПривет!",
    )
  assert string.contains(
    call.request.body,
    "Pinterest, TikTok, Instagram, and Vimeo",
  )
  assert string.contains(
    call.request.body,
    "Pinterest, TikTok, Instagram, Vimeo и других сайтов",
  )
}

pub fn invalid_message_test() {
  let incoming = factory.text_update(text: "Definitely not a link")
  let #(api_client, calls) = mock.message_client()
  let deps =
    bot.Dependencies(process.new_subject(), process.new_subject(), 1000)
  let assert Ok(_) = route(incoming, deps, api_client)
  let _ =
    mock.assert_called_with_body(
      calls,
      "sendMessage",
      "video link.\\n\\nПожалуйста, пришлите",
    )
}

pub fn busy_user_test() {
  use subject <- with_tracker(5000)
  let incoming = factory.text_update(text: "https://example.com/video")
  let assert Ok(_) = tracker.acquire(subject, incoming.from_id)
  let jobs = process.new_subject()
  let #(api_client, calls) = mock.message_client()
  let assert Ok(_) =
    route(incoming, bot.Dependencies(jobs, subject, 1000), api_client)
  let _ =
    mock.assert_called_with_body(
      calls,
      "sendMessage",
      "previous video.\\n\\nПожалуйста, дождитесь",
    )
  assert process.receive(jobs, 0) == Error(Nil)
}

pub fn video_upload_and_cleanup_test() {
  use subject <- with_tracker(5000)
  let uploads = process.new_subject()
  let #(api_client, calls) =
    mock.routed_client([
      mock.route_with_response("deleteMessage", mock.bool_response()),
      mock.route_with_response("sendChatAction", mock.bool_response()),
      mock.route_with_response("sendMessage", mock.message_response()),
    ])
  let api_client =
    client.set_fetch_bits_client(api_client, fn(req) {
      process.send(uploads, req)
      Ok(
        response.new(200)
        |> response.set_body(bit_array.from_string(mock.message_response())),
      )
    })

  let jobs = process.new_subject()
  let incoming = factory.text_update(text: "https://example.com/video")
  let assert Ok(_) =
    route(incoming, bot.Dependencies(jobs, subject, 1000), api_client)
  let directory = finish_download(jobs)
  let assert Ok(video) = process.receive(uploads, 1000)
  assert string.ends_with(video.path, "/sendVideo")
  let assert Ok(body) = bit_array.to_string(video.body)
  assert string.contains(body, "name=\"video\"")
  assert string.contains(body, "video fixture")
  tracker.wait_until_idle(subject, 1000)
  assert process.receive(uploads, 0) == Error(Nil)
  let _ = mock.assert_called_with_path(calls, "deleteMessage")
  assert simplifile.is_directory(directory) != Ok(True)
  assert tracker.acquire(subject, incoming.from_id) |> is_ok
}

pub fn upload_error_edits_status_and_removes_files_test() {
  use subject <- with_tracker(5000)
  let uploads = process.new_subject()
  let #(api_client, calls) =
    mock.routed_client([
      mock.route_with_response("sendChatAction", mock.bool_response()),
      mock.route_with_response("sendMessage", mock.message_response()),
      mock.route_with_response("editMessageText", mock.message_response()),
    ])
  let api_client =
    client.set_fetch_bits_client(api_client, fn(req) {
      process.send(uploads, req.path)
      Ok(
        response.new(400)
        |> response.set_body(bit_array.from_string(
          "{\"ok\":false,\"error_code\":400,\"description\":\"Invalid video\"}",
        )),
      )
    })
  let jobs = process.new_subject()
  let incoming = factory.text_update(text: "https://example.com/video")
  let assert Ok(_) =
    route(incoming, bot.Dependencies(jobs, subject, 1000), api_client)
  let directory = finish_download(jobs)

  tracker.wait_until_idle(subject, 1000)
  let _ =
    mock.assert_called_with_body(
      calls,
      "editMessageText",
      "Please try again later.\\n\\nНе удалось отправить видео.",
    )
  let assert Ok(video) = process.receive(uploads, 1000)
  assert string.ends_with(video, "/sendVideo")
  assert process.receive(uploads, 0) == Error(Nil)
  assert simplifile.is_directory(directory) != Ok(True)
  assert tracker.acquire(subject, incoming.from_id) |> is_ok
}

pub fn download_timeout_edits_status_and_releases_test() {
  use subject <- with_tracker(5000)
  let jobs = process.new_subject()
  let incoming = factory.text_update(text: "https://example.com/video")
  let #(api_client, calls) =
    mock.routed_client([
      mock.route_with_response("sendChatAction", mock.bool_response()),
      mock.route_with_response("sendMessage", mock.message_response()),
      mock.route_with_response("editMessageText", mock.message_response()),
    ])
  let assert Ok(_) =
    route(incoming, bot.Dependencies(jobs, subject, 20), api_client)
  let assert Ok(worker.Download(..)) = process.receive(jobs, 1000)
  tracker.wait_until_idle(subject, 1000)
  let _ =
    mock.assert_called_with_body(
      calls,
      "editMessageText",
      "Please try again later.\\n\\nСкачивание заняло слишком много времени.",
    )
  assert tracker.acquire(subject, incoming.from_id) |> is_ok
}

fn finish_download(jobs: process.Subject(worker.Message)) -> String {
  let assert Ok(worker.Download(id, _, reply_to, _)) =
    process.receive(jobs, 1000)
  let directory =
    "build/upload-test-"
    <> bit_array.base16_encode(crypto.strong_random_bytes(8))
  let path = directory <> "/video.mp4"
  let assert Ok(_) = simplifile.create_directory(directory)
  let assert Ok(_) = simplifile.write(path, "video fixture")
  let assert Ok(_) = simplifile.write(path <> ".part", "partial")
  let accepted = process.new_subject()
  process.send(
    reply_to,
    worker.Done(id, worker.DownloadFile(path, directory), accepted),
  )
  let assert Ok(Nil) = process.receive(accepted, 1000)
  directory
}

fn with_tracker(
  ttl_ms: Int,
  run: fn(process.Subject(tracker.Message)) -> Nil,
) -> Nil {
  let name = process.new_name("tracker_test")
  let assert Ok(started) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(tracker.supervised(name, ttl_ms))
    |> supervisor.start
  run(process.named_subject(name))
  process.unlink(started.pid)
  process.kill(started.pid)
}

fn route(incoming, deps, api_client) {
  let ctx =
    context.context_with_all(
      session: Nil,
      update: incoming,
      key: "test_chat",
      bot_info: factory.bot_user(),
      dependencies: deps,
    )
  router.handle(bot.routes(), context.with_client(ctx, api_client), incoming)
}

fn is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}
