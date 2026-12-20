# system_output() errors if the command fails

    Code
      system_output("sh", c("-c", "exit 3"))
    Condition
      Error:
      ! Command `'sh' '-c' 'exit 3'` failed.
      x Exit status 3.

---

    Code
      system_output("sh", c("-c", "echo oops >&2; exit 1"), quiet = TRUE)
    Condition
      Error:
      ! Command `'sh' '-c' 'echo oops >&2; exit 1'` failed.
      x Exit status 1.

# system_output() shows braces in the command and its output as is

    Code
      system_output("sh", c("-c", "echo '{x}' >&2; exit 1", "{y}"))
    Message
      {x}
    Condition
      Error:
      ! Command `'sh' '-c' "echo '{x}' >&2; exit 1" '{y}'` failed.
      x Exit status 1.

# system_output() errors for a command that can't be run

    Code
      system_output("covr-command-that-does-not-exist", quiet = TRUE)
    Condition
      Error:
      ! Command `'covr-command-that-does-not-exist'` failed.
      x Exit status 127.

# wrap_command() wraps long commands with continuation markers

    Code
      cat(wrap_command(
        "gcov --object-directory dir --branch-probabilities file.c"),
      "\n")
    Output
      gcov  \
        --object-directory  \
        dir  \
        --branch-probabilities  \
        file.c  

