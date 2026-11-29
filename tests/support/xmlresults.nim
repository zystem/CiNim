## The results of a test file as XML in the JUnit format, in the file that CINIM_TEST_XML names (E-004; the owner's rule for every project: what decides something reads XML, not the console).
## No test imports it: tools/test/run.sh puts it into the program with `--import`, so a new test has it without a line of its own. Without the variable it does nothing.
## std/unittest has the formatter and no flag for it. The file is flushed after every test, so a crash keeps what had ended; a process that leaves early does not close the file properly,
## which is how the reader (tools/test/testresults.nim) knows that the results are not complete.
import std/[os, unittest, streams, exitprocs]

type Flusher = ref object of OutputFormatter
  stream: FileStream

method testEnded(f: Flusher; testResult: TestResult) {.gcsafe.} =
  f.stream.flush()

let path = getEnv("CINIM_TEST_XML")
if path.len > 0:
  delEnv("CINIM_TEST_XML")                      # a program that the test starts, itself among them, must not write over the file
  let stream = newFileStream(path, fmWrite)
  if not stream.isNil:
    let xml = newJUnitOutputFormatter(stream)
    # the exit procedure runs after the globals of the program were destroyed: these two must outlive that
    GC_ref(xml)
    GC_ref(stream)
    addOutputFormatter(defaultConsoleFormatter())
    addOutputFormatter(xml)
    addOutputFormatter(Flusher(stream: stream))
    addExitProc(proc () = xml.close())
