import gleam/bytes_tree
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response
import mist

pub fn supervised(port: Int) {
  mist.new(handle)
  |> mist.bind("0.0.0.0")
  |> mist.port(port)
  |> mist.supervised
}

fn handle(
  req: Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let status = case req.method, req.path {
    http.Get, "/"
    | http.Get, "/healthz"
    | http.Head, "/"
    | http.Head, "/healthz"
    -> 200
    _, _ -> 404
  }
  let body = case req.method, status {
    http.Head, _ -> ""
    _, 200 -> "OK\n"
    _, _ -> "Not found\n"
  }
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}
