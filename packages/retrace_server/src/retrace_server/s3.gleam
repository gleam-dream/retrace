//// S3 adapter using bucket's signed requests and a bounded request timeout.
//// Credentials are supplied by the host; this module never reads the environment.

import bucket
import bucket/create_bucket
import bucket/delete_object
import bucket/get_object
import bucket/put_object
import gleam/httpc
import gleam/result
import retrace_server.{
  type ObjectStore, type StorageError, Missing, Refused, Unavailable,
}

pub fn store(credentials: bucket.Credentials, name: String) -> ObjectStore {
  retrace_server.ObjectStore(
    fn(key, body) {
      use response <- result.try(
        put_object.request(name, key, body)
        |> put_object.build(credentials)
        |> send,
      )
      put_object.response(response)
      |> result.replace(Nil)
      |> result.map_error(failure(response.status, _))
    },
    fn(key) {
      use response <- result.try(
        get_object.request(name, key)
        |> get_object.build(credentials)
        |> send,
      )
      case get_object.response(response) {
        Ok(get_object.Found(body)) -> Ok(body)
        Ok(get_object.NotFound) -> Error(Missing)
        Error(error) -> Error(failure(response.status, error))
      }
    },
  )
}

/// What an answer other than success means. A 4xx answer is a refusal, except a
/// timeout and a request to slow down, which say nothing final. S3 answers a
/// timeout with status 400 and the code `RequestTimeout`, so a 400 without a
/// code to read, as `get_object` returns it, is no refusal either.
fn failure(status: Int, error: bucket.BucketError) -> StorageError {
  case status, error {
    _, bucket.S3Error(error: bucket.ErrorObject(code: "RequestTimeout", ..), ..)
    -> Unavailable
    400, bucket.UnexpectedResponseError(_) -> Unavailable
    400, bucket.S3Error(error: bucket.ErrorObject(code: "", ..), ..) ->
      Unavailable
    404, _ -> Missing
    408, _ | 429, _ -> Unavailable
    _, _ if status >= 400 && status < 500 -> Refused
    _, _ -> Unavailable
  }
}

fn send(request) {
  httpc.configure()
  |> httpc.timeout(5000)
  |> httpc.dispatch_bits(request)
  |> result.replace_error(Unavailable)
}

/// Explicit setup helper for a local example, not part of ordinary admission.
pub fn create(
  credentials: bucket.Credentials,
  name: String,
) -> Result(Nil, StorageError) {
  use response <- result.try(
    create_bucket.request(name)
    |> create_bucket.build(credentials)
    |> send,
  )
  // Existing buckets should normally be provisioned by the host.
  case response.status {
    200 | 409 -> Ok(Nil)
    _ -> Error(Unavailable)
  }
}

/// Idempotent deletion adapter. An object that does not exist counts as deleted.
pub fn remove(
  credentials: bucket.Credentials,
  name: String,
  key: String,
) -> Result(Nil, StorageError) {
  use response <- result.try(
    delete_object.request(name, key)
    |> delete_object.build(credentials)
    |> send,
  )
  case delete_object.response(response) {
    Ok(_) -> Ok(Nil)
    Error(bucket.S3Error(404, bucket.ErrorObject(code: "NoSuchKey", ..))) ->
      Ok(Nil)
    // Any other 404, such as a missing bucket, says nothing about the object.
    Error(_) if response.status == 404 -> Error(Refused)
    Error(error) -> Error(failure(response.status, error))
  }
}
