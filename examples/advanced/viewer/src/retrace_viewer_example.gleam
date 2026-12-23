import retrace_example/api
import retrace_example/domain
import retrace_example/local_archive
import retrace_frontend/viewer

pub fn main() -> fn() -> Nil {
  let artifacts =
    viewer.artifacts("/artifacts")
    |> viewer.with_development(
      api.build(),
      domain.contract,
      case local_archive.selected() {
        True -> "/frame.html"
        False -> "/dev-frame.html"
      },
    )
  let source = case local_archive.selected() {
    True -> local_archive.source()
    False -> viewer.collector(api.endpoint())
  }
  let config = viewer.new(source, artifacts)
  let assert Ok(dispose) =
    viewer.Config(..config, max_entries: 2000)
    |> viewer.mount("#viewer")
  dispose
}
