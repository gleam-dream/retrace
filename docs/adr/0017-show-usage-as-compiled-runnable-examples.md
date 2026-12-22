# Show usage as compiled, runnable examples

<a id="adr-0017"></a>

Recorded on 2026-10-17.

## Decision

Usage lives as code that compiles and runs, not as a prose guide. Each usage topic has
source in an example or consumer and a check that fails when the library's API or
behavior moves. The topics are the replayable definition, capture and delivery with
replay of the delivered batches, the historical replay frame, the viewer, custom storage
and upload and viewer source in Gleam, build identity and preserved artifacts, and
installation from Git. `examples/README.md` lists each topic with its source and check.

README Gleam snippets are verbatim excerpts of that compiled source, and the shared snips
check keeps them in step. Retrace keeps no changelog, and it
has no external oracle or benchmark suite, so it keeps no oracle or benchmark document.

## Context

Prose cannot fail when a signature changes, so guides drift from the code they describe.
Executable examples are checked by the repository gate and the services checks.

## Consequences

An example that stops compiling or running fails `bash dev/check.sh` instead of misleading a
reader. A new usage topic adds code and a check, not a page. Topics that need a browser,
database or device stay in their own evidence classes, and the topic table names the lane.
