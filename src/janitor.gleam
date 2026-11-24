import config.{type JanitorConfig}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/otp/actor
import gleam/otp/supervision
import gleam/string
import shellout

const interval_ms = 60_000

type Message {
  Sweep
}

pub fn supervised(settings: JanitorConfig) {
  supervision.worker(fn() {
    actor.new_with_initialiser(1000, fn(self) {
      let _ = process.send_after(self, interval_ms, Sweep)
      actor.initialised(self) |> Ok
    })
    |> actor.on_message(fn(self, _message) {
      sweep(settings)
      let _ = process.send_after(self, interval_ms, Sweep)
      actor.continue(self)
    })
    |> actor.start
  })
}

fn sweep(settings: JanitorConfig) -> Nil {
  // Only visit this application's job directories, even if the root is shared.
  let args = [
    ".",
    "-regextype",
    "posix-extended",
    "-depth",
    "-mindepth",
    "1",
    "-maxdepth",
    "2",
    "(",
    "-type",
    "f",
    "-regex",
    "[.]/[0-9a-f]{16}/[^/]+",
    "-o",
    "-type",
    "d",
    "-empty",
    "-regex",
    "[.]/[0-9a-f]{16}",
    ")",
    "-mmin",
    "+" <> int.to_string(settings.file_ttl_minutes),
    "-delete",
  ]
  case
    shellout.command(
      run: "find",
      with: args,
      in: settings.download_dir,
      opt: [],
    )
  {
    Ok(_) -> Nil
    Error(#(_, message)) ->
      io.println_error("Download cleanup failed: " <> string.trim(message))
  }
}
