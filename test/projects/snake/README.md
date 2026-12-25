# Original file I/O regression

This is the `snake` project created with the Dartbrew template at
`1e5aef6a`. The original two tests in [test/io_test.dart](test/io_test.dart)
were recovered from the command that wrote them. The later, intentionally
failing demonstration test is outside this regression.

The first test adds three numbers. The second opens and reads
`sdmc:/ctr-runtime-run.cfg` through `dart:io`. Both tests must run in the
same project on the target.

Azahar writes the run configuration before launch. On a paired console,
dartbrew-link supplies arguments directly. [The console setup](test/paired_io.dart)
creates a temporary input only when the SD file is absent, runs the original
tests unchanged and removes the input if its contents still match. The receipt
identifies both the entry point and the original source.
