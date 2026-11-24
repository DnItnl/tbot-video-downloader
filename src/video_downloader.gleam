import bot
import config.{type Config}
import gleam/erlang/process
import gleam/io
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import health
import janitor
import shellout
import simplifile
import telega
import telega/client
import telega_httpc
import tracker
import worker

const lease_grace_ms = 480_000

const shutdown_wait_ms = 20_000

pub fn main() -> Nil {
  case config.load() {
    Ok(cfg) -> run(cfg)
    Error(error) -> fail(config.error_text(error))
  }
}

fn run(cfg: Config) -> Nil {
  case simplifile.create_directory_all(cfg.worker.download_dir) {
    Ok(_) -> start(cfg)
    Error(_) -> fail("Could not create the download directory.")
  }
}

fn start(cfg: Config) -> Nil {
  let worker_name = process.new_name("worker")
  let tracker_name = process.new_name("tracker")
  let jobs = process.named_subject(worker_name)
  let jobs_tracker = process.named_subject(tracker_name)

  let api_client =
    telega_httpc.new(cfg.telegram_token)
    |> client.set_max_retry_attempts(0)
  let telegram =
    telega.new(api_client)
    |> telega.dependencies(bot.Dependencies(
      jobs,
      jobs_tracker,
      cfg.reply_timeout_ms,
    ))
    |> telega.router(bot.routes())
    |> telega.with_allowed_updates(["message"])
    |> telega.with_on_shutdown(fn() {
      tracker.wait_until_idle(jobs_tracker, shutdown_wait_ms)
    })
    |> telega.with_signal_handlers
    |> telega.supervised

  let maintenance =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(janitor.supervised(cfg.janitor))
    |> supervisor.add(tracker.supervised(
      tracker_name,
      cfg.reply_timeout_ms + lease_grace_ms,
    ))
    |> supervisor.supervised

  let app =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(worker.supervised(worker_name, cfg.worker))
    |> supervisor.add(maintenance)
    |> supervisor.add(telegram)
  let app = case cfg.health_port {
    Some(port) -> supervisor.add(app, health.supervised(port))
    None -> app
  }

  case supervisor.start(app) {
    Ok(_) -> process.sleep_forever()
    Error(_) ->
      fail(
        "Could not start the application. Check the Telegram token, network, and health port.",
      )
  }
}

fn fail(message: String) -> Nil {
  io.println_error(message)
  shellout.exit(1)
}
