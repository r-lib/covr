#' Record Test Traces During Coverage Execution
#'
#' By setting `options(covr.record_tests = TRUE)`, the result of covr coverage
#' collection functions will include additional data pertaining to the tests
#' which are executed and an index of which tests, at what stack depth, trigger
#' the execution of each trace.
#'
#' This functionality requires that the package code and tests are installed and
#' sourced with the source. For more details, refer to R options, `keep.source`,
#' `keep.source.pkgs` and `keep.parse.data.pkgs`.
#'
#' @section Additional fields:
#'
#' Within the `covr` result, you can explore this information in two places:
#'
#' \itemize{
#'   \item `attr(,"tests")`: A list of call stacks, which results in target code
#'     execution.
#'
#'   \item `$<srcref>$tests`: For each srcref count in the coverage object, a
#'     `$tests` field is now included which contains a matrix with four columns,
#'     "test", "call", "depth" and "i". "test" is the test number
#'     (corresponding to the index of the test in `attr(,"tests")`), "call" is
#'     the number of times the test expression was evaluated to produce the
#'     trace hit, "depth" is the stack depth into the target code where the
#'     trace was executed, and "i" is the order of execution for each test.
#' }
#'
#' @section Test traces:
#'
#' The content of test traces are dependent on the unit testing framework that
#' is used by the target package. The behavior is contingent on the available
#' information in the sources kept for the testing files.
#'
#' Test traces are extracted by the following criteria:
#'
#' 1. If any `srcref` files are are provided by a file within [covr]'s temporary
#'    library, all calls from those files are kept as a test trace. This will
#'    collect traces from tests run with common testing frameworks such as
#'    `testthat` and `RUnit`.
#' 1. Otherwise, as a conservative fallback in situations where no source
#'    references are found, or when none are from within the temporary
#'    directory, the entire call stack is collected.
#'
#' These calls are subsequently subset for only those up until the call to
#' [covr]'s internal `count` function, and will always include the last call in
#' the call stack prior to a call to `count`.
#'
#' Environments in the recorded calls are replaced with [emptyenv()], so that
#' the objects they hold aren't saved with the coverage. This includes
#' environments passed to [do.call()], such as R6 objects or a Shiny session,
#' the environments of functions, such as the function of an R6 active binding,
#' and environments in attributes, such as the function a Shiny render function
#' wraps. Source references are kept.
#'
#' To find which tests ran each line of code, use [tally_tests()].
#'
#' @examples
#' fcode <- '
#' f <- function(x) {
#'   if (x)
#'     f(!x)
#'   else
#'     FALSE
#' }'
#'
#' cov <- withr::with_options(
#'   list(covr.record_tests = TRUE),
#'   code_coverage(fcode, "f(TRUE)")
#' )
#'
#' # extract executed test code for the first test
#' tail(attr(cov, "tests")[[1L]], 1L)
#' # [[1]]
#' # f(TRUE)
#'
#' # extract test itemization per trace
#' cov[[3]][c("srcref", "tests")]
#' # $srcref
#' # f(!x)
#' #
#' # $tests
#' #      test call depth i
#' # [1,]    1    1     2 4
#'
#' # reconstruct the code path of a test by ordering test traces by [,"i"]
#' lapply(cov, `[[`, "tests")
#' # $`source.Ref2326138c55:4:6:4:10:6:10:4:4`
#' #      test call depth i
#' # [1,]    1    1     1 2
#' #
#' # $`source.Ref2326138c55:3:8:3:8:8:8:3:3`
#' #      test call depth i
#' # [1,]    1    1     1 1
#' # [2,]    1    1     2 3
#' #
#' # $`source.Ref2326138c55:6:6:6:10:6:10:6:6`
#' #      test call depth i
#' # [1,]    1    1     2 4
#'
#' @name covr.record_tests
NULL

#' Tally which tests ran each line
#'
#' Builds a traceability matrix from coverage recorded with
#' `options(covr.record_tests = TRUE)`: which tests ran each line of code. Use
#' it to find the tests to rerun after changing some lines, or the tests
#' exercising a function.
#'
#' Lines are those of [tally_coverage()] with `by = "line"`, so blank lines,
#' comments, lines with only punctuation and excluded lines are left out. A
#' test is a top level call in a test file that ran package code, such as an
#' expectation; see [covr.record_tests].
#'
#' @param x a coverage object computed with
#'   `options(covr.record_tests = TRUE)`.
#' @return A `data.frame` with one row for each line and each test that ran
#'   it, and the columns:
#'
#'   * `filename`, `functions`, `line`: the line of code, as in
#'     [tally_coverage()].
#'   * `test_file`, `test_line`: where the test call is. For
#'     [package_coverage()], test files are relative to the package directory,
#'     e.g. `tests/testthat/test-foo.R`. `NA` if the test has no source
#'     references.
#'   * `test`: the description of the enclosing `test_that()` or `it()` call,
#'     or `NA`.
#'   * `value`: the number of times the test ran the line.
#' @examples
#' cov <- withr::with_options(
#'   list(covr.record_tests = TRUE),
#'   code_coverage(
#'     "f <- function(x) {\n  if (x) 'yes' else 'no'\n}",
#'     "f(TRUE)\nf(FALSE)"
#'   )
#' )
#' tests <- tally_tests(cov)
#' tests
#'
#' # The tests that ran lines 1 to 2
#' unique(tests[tests$line %in% 1:2, c("test_file", "test_line")])
#' @export
tally_tests <- function(x) {
  # Without any test hits the `tests` attribute is dropped, but each element
  # still has an empty `tests` matrix.
  tests <- attr(x, "tests")
  recorded <- !is.null(tests) ||
    any(vlapply(unclass(x), function(xx) !is.null(xx$tests)))
  if (!recorded) {
    covr_abort(c(
      "{.arg x} has no recorded tests.",
      i = "Compute coverage with {.code options(covr.record_tests = TRUE)}."
    ))
  }

  res <- data.frame(
    filename = character(),
    functions = character(),
    line = integer(),
    test_file = character(),
    test_line = integer(),
    test = character(),
    value = integer(),
    stringsAsFactors = FALSE
  )

  # Test hits of each element of `x`: one row for each execution.
  hits <- lapply(unclass(x), function(xx) {
    tally <- xx$tests
    if (!NROW(tally)) {
      return(integer())
    }
    tally[, "test"]
  })
  element <- rep(seq_along(hits), viapply(hits, length))
  test <- unlist(hits, use.names = FALSE)
  if (!length(test)) {
    return(res)
  }
  counts <- aggregate(
    list(value = rep(1L, length(test))),
    list(element = element, test = test),
    sum
  )

  # The lines each element is innermost on, as in tally_coverage().
  df <- as.data.frame(x, sort = FALSE)
  df$value <- seq_len(NROW(df))
  df <- df[!is.na(df$first_line), , drop = FALSE]
  lines <- innermost_lines(df)
  lines <- drop_lines(lines, non_code_lines(x))
  lines <- drop_lines(lines, attr(x, "excluded_lines"))
  names(lines)[names(lines) == "value"] <- "element"

  m <- merge(lines, counts, by = "element")
  if (!NROW(m)) {
    return(res)
  }
  m$functions <- addNA(m$functions)
  m <- aggregate(
    value ~ filename + functions + line + test,
    data = m,
    FUN = max,
    na.action = na.pass
  )

  info <- test_info(tests, x)
  res <- data.frame(
    filename = m$filename,
    functions = as.character(m$functions),
    line = m$line,
    test_file = info$file[m$test],
    test_line = info$line[m$test],
    test = info$description[m$test],
    value = m$value,
    stringsAsFactors = FALSE
  )
  res <- res[
    order(res$filename, res$line, res$test_file, res$test_line, res$test),
  ]
  rownames(res) <- NULL
  res
}

# The file, line and `test_that()` description of each recorded test. Test
# names are the full path of the test file followed by the eight numbers of
# the srcref, or empty without source references.
test_info <- function(tests, x) {
  nms <- names(tests) %||% rep("", length(tests))
  srcref_re <- "(:-?[0-9]+){8}$"
  has_src <- grepl(srcref_re, nms)

  file <- rep(NA_character_, length(nms))
  line <- rep(NA_integer_, length(nms))
  file[has_src] <- sub(srcref_re, "", nms[has_src])
  line[has_src] <- as.integer(
    sub("^:(-?[0-9]+).*$", "\\1", regmatches(nms, regexpr(srcref_re, nms)))
  )

  # tools::testInstalledPackage() runs the tests from a copy of the tests
  # directory, `<pkg>-tests`, in the temporary library. With several packages,
  # the tests of each are in the `tests` directory of its source.
  pkgs <- attr(x, "package")
  for (i in seq_along(pkgs$package)) {
    pkg <- gsub(".", "\\.", pkgs$package[[i]], fixed = TRUE)
    tests_dir <- if (length(pkgs$package) > 1L) {
      paste0(pkgs$path[[i]], "/tests/")
    } else {
      "tests/"
    }
    m <- regexpr(paste0("^.*/", pkg, "/", pkg, "-tests/"), file)
    found <- !is.na(m) & m > 0
    file[found] <- paste0(
      tests_dir,
      substring(file[found], attr(m, "match.length")[found] + 1)
    )
  }
  file <- to_relative_path(file, attr(x, "root"))

  description <- vcapply(tests, function(trace) {
    for (call in rev(trace)) {
      if (
        is.call(call) &&
          length(call) > 1 &&
          is.character(call[[2]]) &&
          deparse(call[[1]])[[1]] %in%
            c("test_that", "testthat::test_that", "it", "testthat::it")
      ) {
        return(call[[2]])
      }
    }
    NA_character_
  })

  list(file = file, line = line, description = unname(description))
}

# Append a test trace to a counter, updating global current test
#
# @param key generated with `key()`
count_test <- function(key) {
  n_calls_into_covr <- 2L

  if (is_current_test_finished()) {
    update_current_test()
  }

  # ignore if .counter was not created with record_tests (nested coverage calls)
  if (is.null(.counters[[key]]$tests)) {
    return()
  }

  .current_test$i <- .current_test$i + 1L

  # expand infrequently as new tests are added, doubling matrix size as needed
  tests <- .counters[[key]]$tests
  n <- NROW(tests$tally)
  if (.counters[[key]]$value > n) {
    tests$tally <- rbind(tests$tally, matrix(NA_integer_, ncol = 4L, nrow = n))
  }

  # ignore if .current_test was not initialized properly yet
  if (length(.current_test$index) == 0) {
    return()
  }

  # test number
  tests$.data[[1L]] <- .current_test$index

  # test call number (for test expressions that are called multiple times)
  tests$.data[[2L]] <- .current_test$call_count

  # call stack depth when trace is hit
  tests$.data[[3L]] <- sys.nframe() -
    length(.current_test$frames) -
    n_calls_into_covr +
    1L

  # number of traces hit by the test so far
  tests$.data[[4L]] <- .current_test$i

  tests$.value <- .counters[[key]]$value
  with(tests, tally[.value, ] <- .data)
}

# Initialize a new test counter for a coverage trace
#
# Initialize a test counter, a matrix used to tally tests, their stack depth
# and the execution order as the trace associated with `key` is hit. Each test
# trace is an environment, which allows assignment into a pre-allocated `tests`
# matrix with minimal reallocation.
#
# The `tests` matrix has columns `test`, `call`, `depth` and `i`, corresponding
# to the test index (the index of the associated test in `.counters$tests`),
# the number of times the test expression was evaluated, the stack depth when
# the trace is evaluated and the number of traces that have been hit so far
# during test evaluation.
#
# @param key generated with `key()`
new_test_counter <- function(key) {
  .counters[[key]]$tests <- new.env(parent = baseenv())
  .counters[[key]]$tests$.data <- vector("integer", 4L)
  .counters[[key]]$tests$.value <- integer(1L)
  .counters[[key]]$tests$tally <- matrix(
    NA_integer_,
    ncol = 4L,
    # initialize with 4 empty rows, only expanded once populated
    nrow = 4L,
    # cols: test index; call index; call stack depth of covr:::count; execution order index
    dimnames = list(c(), c("test", "call", "depth", "i"))
  )
}

# Update current test if unit test expression has progressed
#
# Updating a test logs some metadata regarding the current call stack, noteably
# trying to capture information about the call stack prior to the covr::count
# call being traced.
#
# There are a couple patterns of behavior, which try to accommodate a variety
# of testing suites:
#
# - `testthat`: During execution of `testthat`'s `test_*` functions, files are
#   sourced and the working directory is temporarily changed to the package
#   `/tests` directory. Knowing this, calls in the call stack which are
#   relative to this directory are extracted and recorded.
# - `custom`: Any other custom test suites may not have source kept with their
#   execution, in which case the entire test call stack is kept.
#
# Checks to see if the current call stack has the same `srcref` (or expression,
# if no source is available) at the same frame prior to entering into a package
# where `covr:::count` is called.
update_current_test <- function() {
  syscalls <- sys.calls()
  syscall_first_count <- Position(is_covr_count_call, syscalls, nomatch = -1L)
  if (syscall_first_count < 2L) {
    return()
  } # skip if nothing before covr::count
  syscall_srcfile <- vcapply(syscalls, get_source_filename, normalize = TRUE)

  has_srcfile <- viapply(syscall_srcfile, length) > 0L
  srcfile_tmp <- logical(length(has_srcfile))
  srcfile_tmp[has_srcfile] <- in_installed_tests(syscall_srcfile[has_srcfile])

  test_frames <- if (any(srcfile_tmp)) {
    # if possible, try to take any frames within the temporary library
    which(srcfile_tmp)
  } else {
    # otherwise, default to taking all syscalls up until covr:::count
    seq_len(syscall_first_count - 1L)
  }

  # add in outer frame, which may call intermediate .Internal or .External
  exec_frames <- unique(c(test_frames, syscall_first_count - 1L))

  # build updated current test data, isolating relevant frames
  .current_test$trace <- lapply(syscalls[exec_frames], strip_envs)
  .current_test$i <- 0L
  .current_test$frames <- exec_frames
  # The test is the innermost call with a srcref that isn't in the body of the
  # function that made it. Such calls are in code called by the tests, e.g.
  # rlang's `eval_bare()` evaluating an expectation's code when rlang was
  # installed with source references, which would give every test the same
  # key.
  last <- Position(
    function(i) {
      has_srcref(.current_test$trace[[i]]) &&
        !in_caller_body(exec_frames[[i]], .current_test$trace[[i]])
    },
    seq_along(exec_frames),
    right = TRUE,
    nomatch = length(exec_frames)
  )
  .current_test$last_frame <- exec_frames[[last]]

  # The frame is only referenced weakly, and the call holds no environments, so
  # that the objects in them can be garbage collected once the test is done with
  # them (#627).
  .current_test$src_env <- weakref(
    sys.frame(which = .current_test$last_frame - 1L)
  )
  .current_test$src_call <- .current_test$trace[[last]]
  # might be NULL if srcrefs aren't kept during building / sourcing
  .current_test$srcref <- getSrcref(.current_test$src_call)
  .current_test$src <- .current_test$srcref %||% .current_test$src_call

  .current_test$key <- current_test_key()
  .current_test$index <- current_test_index()
  .current_test$call_count <- current_test_call_count()

  # NOTE: r-bugs 18348
  # restrict test call lengths to avoid R Rds deserialization limit
  # https://bugs.r-project.org/show_bug.cgi?id=18348
  max_call_len <- 1e4
  call_lengths <- vapply(.current_test$trace, length, numeric(1L))
  if (any(call_lengths > max_call_len)) {
    .current_test$trace <- lapply(
      .current_test$trace,
      truncate_call,
      limit = max_call_len
    )

    covr_warn(c(
      "Truncated a large call captured in a test.",
      i = "R can't read calls longer than {format(max_call_len, big.mark = ',')} elements from trace files."
    ))
  }

  .counters$tests[[.current_test$index]] <- .current_test$trace
  attr(
    .counters$tests[[.current_test$index]],
    "call_count"
  ) <- .current_test$call_count
  names(.counters$tests)[[.current_test$index]] <- .current_test$key
}

# Whether `files`, normalized with `normalize_path()`, are in a package
# installed in the temporary library, such as the tests that
# `tools::testInstalledPackage()` runs from `<lib>/<pkg>/<pkg>-tests` or those
# that `testthat::test_package()` runs from `<lib>/<pkg>/tests`. Other files
# under the library aren't tests run by covr: `R CMD check` uses `<pkg>.Rcheck`
# as the library and runs the tests from `<pkg>.Rcheck/tests`, so all of covr's
# own tests would be taken as the test.
in_installed_tests <- function(files) {
  lib <- sub("/?$", "/", normalize_path(.libPaths()[[1]]))
  # a file name is NA for code parsed with `srcfilecopy(NA, ...)`
  in_lib <- startsWith(files, lib) %in% TRUE
  pkg <- sub("/.*", "", substring(files[in_lib], nchar(lib) + 1L))
  in_lib[in_lib] <- file.exists(paste0(lib, pkg, "/DESCRIPTION"))
  in_lib
}

# Build key for the current test
#
# If the current test has a srcref, a unique character key is built from its
# srcref. Otherwise, an empty string is returned.
#
# @return A unique character string if the test call has a srcref, or an empty
#   string otherwise.
current_test_key <- function() {
  if (!inherits(.current_test$src, "srcref")) {
    return("")
  }
  file.path(
    dirname(get_source_filename(.current_test$src, normalize = TRUE)),
    key(.current_test$src)
  )
}

# Retrieve the index for the test in `.counters$tests`
#
# If the test was encountered before, the index will be the index of the test
# in the logged tests list. Otherwise, the index will be the next index beyond
# the length of the tests list.
#
# @return An integer index for the test call
current_test_index <- function() {
  # check if test has already been encountered and reuse test index
  if (inherits(.current_test$src, "srcref")) {
    # when tests have srcrefs, we can quickly compare test keys
    match(
      .current_test$key,
      names(.counters$tests),
      nomatch = length(.counters$tests) + 1L
    )
  } else {
    # otherwise we compare call stacks, ignoring the "call_count" attribute of
    # the recorded ones
    Position(
      function(t) {
        attr(t, "call_count") <- NULL
        identical(t, .current_test$trace)
      },
      .counters$tests,
      right = TRUE,
      nomatch = length(.counters$tests) + 1L
    )
  }
}

# Retrieve the number of times the test call was called
#
# A single test expression might be evaluated many times. Each time the same
# expression is called, the call count is incremented.
#
# @return An integer value representing the number of calls of the current
#   call into the package from the testing suite.
current_test_call_count <- function() {
  if (.current_test$index <= length(.counters$tests)) {
    attr(.counters$tests[[.current_test$index]], "call_count") + 1L
  } else {
    1L
  }
}

# Truncate call objects to limit the number of arguments
#
# A helper to circumvent R errors when deserializing large call objects from
# Rds. Trims the number of arguments in a call object, and replaces the last
# argument with a `<truncated>` symbol.
#
# @param call_obj A (possibly large) `call` object
# @param limit A `call` length limit to impose
# @return The `call_obj` with arguments trimmed
truncate_call <- function(call_obj, limit = 1e4) {
  if (length(call_obj) < limit) {
    return(call_obj)
  }
  call_obj <- head(call_obj, limit)
  call_obj[[length(call_obj)]] <- quote(`<truncated>`)
  call_obj
}

# Calls from `sys.calls()` can contain objects rather than expressions. R
# evaluates active bindings, such as those of R6 classes, by calling the
# binding's function directly, and `do.call()` inlines the objects passed to it,
# e.g. Shiny's `drawPlot(session = <ShinySession>, func = <function>)`. The
# environments they hold, those of functions, environments such as R6 objects,
# and those in attributes, such as the function a Shiny render function wraps,
# can hold anything: they would be saved with the recorded test, making it huge
# (#805), and serializing some objects (e.g. data read with arrow) crashes R
# (#573). They aren't needed to report the test, so they are replaced with the
# empty environment. Source references are kept.
#
# This runs for every frame of each test, so only the parts that hold
# environments are walked, which is checked in C (#627), and only those are
# reassigned, as `[[<-` on a call has to walk its arguments, and calls can be
# very long (see `truncate_call()`).
strip_envs <- function(x) {
  if (!has_env(x)) {
    return(x)
  }
  if (is.environment(x)) {
    return(emptyenv())
  }
  if (typeof(x) == "closure") {
    environment(x) <- emptyenv()
  }
  for (i in env_elements(x)) {
    x[[i]] <- strip_envs(x[[i]])
  }
  attrs <- attributes(x)
  for (name in setdiff(names(attrs), srcref_attributes)) {
    if (has_env(attrs[[name]])) {
      attr(x, name) <- strip_envs(attrs[[name]])
    }
  }
  x
}

srcref_attributes <- c("srcref", "srcfile", "wholeSrcref")

has_env <- function(x) {
  .Call(covr_has_env, x)
}

env_elements <- function(x) {
  .Call(covr_env_elements, x)
}

# Returns TRUE if we've moved on from test reflected in .current_test
#
# Quickly dismiss the need to update the current test if we can. To test if
# we're still in the last test, check if the same srcref (or call, if source is
# not kept) exists at the last recorded calling frame prior to entering a covr
# trace. If this has changed, do a more comprehensive test to see if any of the
# test call stack has changed, in which case we are onto a new test.
is_current_test_finished <- function() {
  is.null(.current_test$src) ||
    .current_test$last_frame > sys.nframe() ||
    !is_current_call(sys.call(which = .current_test$last_frame)) ||
    !identical(
      weakref_key(.current_test$src_env),
      sys.frame(which = .current_test$last_frame - 1L)
    )
}

# Whether `call` is the call of the current test, `src_call`, which has its
# environments removed. Only calls holding environments other than those of
# functions, which `identical()` can ignore, are stripped to compare them, as
# this runs for every trace hit.
is_current_call <- function(call) {
  identical(.current_test$src_call, call, ignore.environment = TRUE) ||
    identical(.current_test$src_call, strip_envs(call))
}

weakref <- function(x) {
  .Call(covr_weakref, x)
}

# The object referenced by `ref`, or `NULL` if it was garbage collected.
weakref_key <- function(ref) {
  .Call(covr_weakref_key, ref)
}

# Is the source bound to the expression
#
# @param expr A language object which may have a `srcref` attribute
# @return A logical value indicating whether the language object has source
has_srcref <- function(expr) {
  !is.null(getSrcref(expr))
}

# Whether `call`, the call of frame `n`, is in the body of the function of the
# frame that made it, according to their srcrefs.
in_caller_body <- function(n, call) {
  if (n < 2L) {
    return(FALSE)
  }
  call_src <- getSrcref(call)
  fn_src <- getSrcref(sys.function(n - 1L))
  if (is.null(call_src) || is.null(fn_src)) {
    return(FALSE)
  }
  identical(
    get_source_filename(call_src, full.names = TRUE),
    get_source_filename(fn_src, full.names = TRUE)
  ) &&
    call_src[[1L]] >= fn_src[[1L]] &&
    call_src[[3L]] <= fn_src[[3L]]
}

# Is the expression a call to covr:::count
#
# @param expr A language object
# @return A logical value indicating whether the object is a call to
#   `covr:::count` or `covr:::count_and_record`.
is_covr_count_call <- function(expr) {
  if (
    identical(expr[[1]], as.symbol(".Call")) ||
      identical(expr[[1]], quote(base::.Call)) ||
      (!is.null(the$count_call) && identical(expr[[1]], the$count_call))
  ) {
    return(
      length(expr) > 1L &&
        identical(expr[[2]], count_routine())
    )
  }
  # Constructed by hand like in `trace_calls()`, to avoid a NOTE from R CMD
  # check
  identical(expr[[1]], call(":::", as.symbol("covr"), as.symbol("count"))) ||
    identical(
      expr[[1]],
      call(":::", as.symbol("covr"), as.symbol("count_and_record"))
    )
}
