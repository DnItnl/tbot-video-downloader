import gleam/dict.{type Dict}
import gleam/erlang/process.{type Name, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import mailbox

pub opaque type Message {
  Acquire(user_id: Int, reply: Subject(Result(Lease, AcquireError)))
  Release(lease: Lease)
  Idle(reply: Subject(Bool))
}

pub opaque type Lease {
  Lease(user_id: Int, id: Reference)
}

pub type AcquireError {
  AlreadyActive
  Unavailable
}

type State {
  State(self: Subject(Message), ttl_ms: Int, leases: Dict(Int, #(Lease, Timer)))
}

pub fn supervised(name: Name(Message), ttl_ms: Int) {
  supervision.worker(fn() { start(name, ttl_ms) })
}

pub fn acquire(
  tracker: Subject(Message),
  user_id: Int,
) -> Result(Lease, AcquireError) {
  query(tracker, Acquire(user_id, _))
  |> result.replace_error(Unavailable)
  |> result.flatten
}

pub fn release(tracker: Subject(Message), lease: Lease) -> Nil {
  let _ = mailbox.send(tracker, Release(lease))
  Nil
}

pub fn wait_until_idle(tracker: Subject(Message), timeout_ms: Int) -> Nil {
  case query(tracker, Idle), timeout_ms > 0 {
    Ok(False), True -> {
      process.sleep(100)
      wait_until_idle(tracker, timeout_ms - 100)
    }
    _, _ -> Nil
  }
}

fn start(name: Name(Message), ttl_ms: Int) {
  actor.new(State(
    self: process.named_subject(name),
    ttl_ms:,
    leases: dict.new(),
  ))
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Acquire(user_id, reply) ->
      case dict.has_key(state.leases, user_id) {
        True -> {
          process.send(reply, Error(AlreadyActive))
          actor.continue(state)
        }
        False -> {
          let lease = Lease(user_id, reference.new())
          let timer =
            process.send_after(state.self, state.ttl_ms, Release(lease))
          process.send(reply, Ok(lease))
          actor.continue(
            State(
              ..state,
              leases: dict.insert(state.leases, user_id, #(lease, timer)),
            ),
          )
        }
      }
    Release(lease) ->
      case dict.get(state.leases, lease.user_id) {
        Ok(#(current, timer)) if current == lease -> {
          let _ = process.cancel_timer(timer)
          actor.continue(
            State(..state, leases: dict.delete(state.leases, lease.user_id)),
          )
        }
        _ -> actor.continue(state)
      }
    Idle(reply) -> {
      process.send(reply, dict.is_empty(state.leases))
      actor.continue(state)
    }
  }
}

fn query(
  tracker: Subject(Message),
  message: fn(Subject(a)) -> Message,
) -> Result(a, Nil) {
  let reply = process.new_subject()
  use _ <- result.try(mailbox.send(tracker, message(reply)))
  process.receive(reply, 1000)
}
