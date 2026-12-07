import Foundation

/// The one place that starts other people's binaries. It no longer uses
/// `Process`, so the plumbing `Process` used to do is checked here.
func runShellTests() {

    Check.suite("a child is started and heard") {
        if let result = try? Shell.run("/bin/echo", ["hello", "there"]) {
            Check.equal(result.text, "hello there\n", "its stdout comes back")
            Check.equal(result.status, 0, "and it exited cleanly")
        } else {
            Check.that(false, "echo ran")
        }
    }

    Check.suite("stdin goes in, stderr and the exit code come out") {
        if let cat = try? Shell.run("/bin/cat", [], stdin: Array("secret line".utf8)) {
            Check.equal(cat.text, "secret line", "what was written to stdin is what cat read")
        } else {
            Check.that(false, "cat ran")
        }
        if let failed = try? Shell.run("/bin/sh", ["-c", "echo nope >&2; exit 3"]) {
            Check.equal(failed.status, 3, "the exit code is the child's")
            Check.that(!failed.ok, "and it counts as a failure")
            Check.equal(failed.err, "nope", "stderr is read separately and trimmed")
        } else {
            Check.that(false, "sh ran")
        }
    }

    Check.suite("a child that hangs is stopped") {
        let started = Date()
        Check.throwsError("sleep past the deadline is reported as no answer") {
            _ = try Shell.run("/bin/sleep", ["30"], timeout: 1)
        }
        Check.that(Date().timeIntervalSince(started) < 10, "and the caller is not kept waiting")
    }

    Check.suite("Sesam's own descriptors stay out of the child") {
        // Descriptor 3 and up are Sesam's, whatever they happen to be. The
        // child should see only stdin, stdout and stderr.
        if let result = try? Shell.run("/bin/sh", ["-c", "ls /dev/fd | wc -l"]) {
            let open = Int(result.text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 99
            Check.that(open <= 5, "only the three pipes and what ls itself opens")
        } else {
            Check.that(false, "sh ran")
        }
    }

    Check.suite("a missing binary is an error, not a crash") {
        Check.throwsError("nothing at the path") {
            _ = try Shell.run("/nonexistent/op", [])
        }
    }
}
