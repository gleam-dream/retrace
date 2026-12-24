//// What the S3 adapter makes of each answer. Only a refusal ends an upload, so
//// an answer that is not final must not count as one.

import bucket
import gleam/http
import gleam/int
import gleam/io
import gleam/list
import retrace_server.{type StorageError, Missing, Refused, Unavailable} as _
import retrace_server/s3

@external(erlang, "s3_checks_ffi", "start")
fn start() -> Int

pub fn run() -> Nil {
  let credentials =
    bucket.credentials("127.0.0.1", "check", "check")
    |> bucket.with_scheme(http.Http)
    |> bucket.with_port(start())
  let store = s3.store(credentials, "checks")
  let answers: List(#(Int, StorageError)) = [
    #(400, Unavailable),
    #(403, Refused),
    #(404, Missing),
    #(408, Unavailable),
    #(412, Refused),
    #(429, Unavailable),
    #(500, Unavailable),
    #(503, Unavailable),
  ]
  list.each(answers, fn(answer) {
    let #(status, expected) = answer
    let key = int.to_string(status)
    assert store.put(key, <<1>>) == Error(expected)
    assert store.get(key) == Error(expected)
    // A 404 without a reason does not show that the object is gone.
    assert s3.remove(credentials, "checks", key)
      == Error(case status {
        404 -> Refused
        _ -> expected
      })
  })
  let invalid = "400.InvalidRequest"
  assert store.put(invalid, <<1>>) == Error(Refused)
  assert s3.remove(credentials, "checks", invalid) == Error(Refused)
  // An S3 error whose code is empty.
  let unnamed = "400."
  assert store.put(unnamed, <<1>>) == Error(Unavailable)
  assert s3.remove(credentials, "checks", unnamed) == Error(Unavailable)
  let timeout = "400.RequestTimeout"
  assert store.put(timeout, <<1>>) == Error(Unavailable)
  assert store.get(timeout) == Error(Unavailable)
  assert s3.remove(credentials, "checks", timeout) == Error(Unavailable)
  assert s3.remove(credentials, "checks", "404.NoSuchBucket") == Error(Refused)
  assert s3.remove(credentials, "checks", "404.NoSuchKey") == Ok(Nil)
  assert s3.remove(credentials, "checks", "204") == Ok(Nil)
  io.println("PASS S3 refusals, missing objects and answers that are not final")
}
