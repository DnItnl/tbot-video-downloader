import gleam/erlang/process.{type Name, type Pid, type Subject}
import gleam/result

pub fn send(subject: Subject(message), message: message) -> Result(Pid, Nil) {
  use owner <- result.try(process.subject_owner(subject))
  case process.subject_name(subject) {
    Ok(name) -> {
      // Send to the resolved PID so a concurrent restart cannot raise on
      // the name or move the request to an actor we are not monitoring.
      let _ = send_raw(owner, #(name, message))
      Nil
    }
    Error(_) -> process.send(subject, message)
  }
  Ok(owner)
}

@external(erlang, "erlang", "send")
fn send_raw(
  owner: Pid,
  packet: #(Name(message), message),
) -> #(Name(message), message)
