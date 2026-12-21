#' Branch coverage
#'
#' By setting `options(covr.branch_coverage = TRUE)` before measuring
#' coverage, covr also records which branches of each *decision* in R code
#' were taken. The decisions are `if`, `switch()`, `for` and `while`, each
#' with two or more branches. Line and expression coverage are the same as
#' without it. Branch coverage is experimental: what counts as a branch, and
#' how branches are stored and reported, may change.
#'
#' The option is read when the code is instrumented, so it has no cost when it
#' is not set. When it is set, every decision that runs also counts its
#' branches, which makes the code slower.
#'
#' @section Branches:
#'
#' * An `if` has two branches, `"TRUE"` and `"FALSE"`. The `"FALSE"` branch
#'   of an `if` without an `else` is taken when the condition is `FALSE`.
#'   Nothing is recorded if the condition is `NA` or otherwise signals an
#'   error.
#' * A `switch()` has a branch for each of its arms, labelled with the name of
#'   the arm. Arms that fall through to the next arm (`switch(x, a = , b = 1)`)
#'   share its branch, labelled `"a, b"`. An unnamed arm is labelled
#'   `"<default>"`, or with its position if all arms are unnamed. A `switch()`
#'   without a default arm has another branch, `"<no match>"`, taken when no
#'   arm matches, including a number that selects no arm. A `switch()` with
#'   `...` as its selector or as an arm, or with an argument spliced with
#'   rlang's `!!!`, has no branches.
#' * A `for` or `while` loop has two branches, `"body"`, taken each time the
#'   loop runs its body, and `"exit"`, taken when the loop finishes: a `for`
#'   loop at the end of its sequence, and a `while` loop when its condition
#'   is `FALSE`. Leaving a loop with `break`, `return()` or an error doesn't
#'   take `"exit"`. As most `for` loops run to the end of their sequence, the
#'   `"body"` branch usually tells more: it is missed by a loop whose body
#'   never ran. For a `for` loop, `break` is only recognised where it is
#'   written in the loop itself, or in the arguments of `{`, `(`, `if`,
#'   `switch()`, `&&`, `||`, assignments, `try()`, `tryCatch()`,
#'   `withCallingHandlers()`, `suppressWarnings()`, `suppressMessages()`,
#'   `invisible()`, `identity()` and `withr::with_*()`, or inside `.()` in
#'   `bquote()` without `where` (also `..()` with `splice = TRUE`). A `break`
#'   in an argument of any other call, e.g. in `eval(quote(break))`, isn't
#'   seen, so `"exit"` can overcount there. An error while a `for` loop is left with
#'   `break`, or a `next` or `break` in the `finally` of `tryCatch()`, can
#'   make `"exit"` undercount.
#'
#' `&&`, `||`, `repeat` and `while (TRUE)` loops have no branches, nor does
#' compiled code.
#'
#' If the line where a decision starts is excluded, e.g. with `# nocov` (see
#' [exclusions]), all its branches are excluded too.
#'
#' @section Results:
#'
#' The branches are in the `branches` attribute of the coverage object, a list
#' with an element for each decision, named like the elements of the coverage
#' object (see [coverage]). Each is a list with the `srcref` of the decision,
#' its `functions`, the `labels` of its branches, and `value`, the number of
#' times each branch was taken. Use `tally_coverage(by = "branch")` for a data
#' frame with one row for each branch, and `percent_coverage(by = "branch")`
#' for the percentage of branches taken.
#'
#' [report()], [file_report()], [lcov()], [cobertura()], [sonarqube()],
#' [codecov()] and [coveralls()] include the branches. The reports show the
#' number of branches taken on each line and the percentage of branches taken
#' in each file, and show a line with branches that weren't all taken as partly
#' covered. Codecov shows such lines as partly covered too, and counts them as
#' not covered in the coverage percentage, so the percentage on Codecov is
#' lower with branch coverage.
#'
#' @examples
#' withr::with_options(list(covr.branch_coverage = TRUE), {
#'   cov <- code_coverage(
#'     "f <- function(x) {\n  if (x > 0) 'positive'\n  'done'\n}",
#'     "f(1)"
#'   )
#' })
#' tally_coverage(cov, by = "branch")
#' percent_coverage(cov, by = "branch")
#' @name covr.branch_coverage
NULL

# Branch coverage of R code (#279), enabled with
# `options(covr.branch_coverage = TRUE)` when the code is instrumented.
#
# Each decision has an entry in the environment `.counters$branches`, keyed
# like a counter by the srcref of the decision, holding its `srcref`,
# `functions`, the `labels` of its branches and their counts in `value`. The
# `branches` element of the counters is handled like their `tests` element: it
# is saved in trace files, merged by `merge_coverage()`, and becomes the
# `branches` attribute of the coverage object.
#
# Branches that are taken in hot code (the arms of loops) are counted in C like
# the traces (see `arm_count()`), and added to `value` by `sync_counts()`.

# Add branch counters to `traced`, the instrumented version of the decision
# `x` whose srcref is `src_ref`.
trace_branches <- function(traced, x, src_ref, parent_functions) {
  switch(
    as.character(x[[1L]]),
    "if" = trace_if(traced, src_ref, parent_functions),
    "switch" = trace_switch(traced, x, src_ref, parent_functions),
    "while" = trace_while(traced, x, src_ref, parent_functions),
    "for" = trace_for(traced, src_ref, parent_functions),
    traced
  )
}

# `if (cond)` and `while (cond)` become
# `if (base::.Call(covr:::covr_branch, keys, cond))`, which counts the first
# arm if `cond` is true and the second if it is false (see `branch_call()`).
# For `if` this also counts the implicit `else` of an `if` without one, and for
# `while` it counts `"exit"` only when the loop finishes, so `break`,
# `return()` and errors need no handling. A literal `while (TRUE)` loop has no
# `"exit"` that could be taken, like `repeat`.
trace_if <- function(traced, src_ref, parent_functions) {
  if (is_dots(traced[[2L]])) {
    return(traced)
  }
  key <- new_branch(src_ref, parent_functions, c("TRUE", "FALSE"))
  traced[[2L]] <- branch_call(key, traced[[2L]])
  traced
}

trace_while <- function(traced, x, src_ref, parent_functions) {
  if (isTRUE(x[[2L]]) || is_dots(x[[2L]])) {
    return(traced)
  }
  key <- new_branch(src_ref, parent_functions, c("body", "exit"))
  traced[[2L]] <- branch_call(key, traced[[2L]])
  traced
}

# A call of the routine `routine` of src/count.c, from the code of a decision.
# Unlike the counters of lines, which only lose their count if a function binds
# `.Call`, the routines of decisions return the condition or `EXPR` they are
# given, so a `.Call` that a function binds would change which branch it
# takes. `dot_call()` calls `base::.Call` in a function that could (see
# `binds_dot_call()`).
decision_call <- function(routine, ...) {
  as.call(list(the$dot_call %||% as.symbol(".Call"), covr_call(routine), ...))
}

# A call of `covr_branch()` (src/count.c) for the condition `cond` of the
# decision `key`, counting its arms under their `arm_count()` keys.
branch_call <- function(key, cond) {
  decision_call("covr_branch", paste0(key, "\r", 1:2), cond)
}

# A `for` loop counts `"body"` (arm 1) at the start of its body and `"exit"`
# (arm 2) just after the loop, which `break` also jumps to. So each `break` of
# the loop is rewritten to take that count back first, `{ <arm -2>; break }`,
# and a loop left with `break` nets no `"exit"`, without any state to tell how
# the loop ended. `return()` and errors skip both. Only code that runs while
# `break` leaves the loop, e.g. the `finally` of `tryCatch()`, can come in
# between, and only an error or a jump in it miscounts. The loop is followed by
# `covr:::count_invisible()`, which returns `invisible(NULL)` like the loop.
trace_for <- function(traced, src_ref, parent_functions) {
  key <- new_branch(src_ref, parent_functions, c("body", "exit"))
  # R's compiler skips nested `for` calls when deciding whether the outer
  # loop needs a jump context. A jump in the sequence targets that outer
  # loop, and in a `.Call()` argument it can't compile to a direct goto.
  # Qualifying the inner `for` makes the compiler inspect its arguments.
  if (any(c("break", "next") %in% all.names(traced[[3L]]))) {
    traced[[1L]] <- base_call("for")
  }
  traced[[4L]] <- call(
    "{",
    arm_count(key, 1L),
    rewrite_breaks(traced[[4L]], arm_count(key, -2L))
  )
  call(
    "{",
    traced,
    as.call(list(covr_call("count_invisible"), paste0(key, "\r", 2L)))
  )
}

# Calls whose arguments are evaluated as code of the loop they are written in,
# so a `break` in them leaves the loop. Other calls, e.g. `quote()`,
# `substitute()` or functions that capture their arguments, are left as they
# are, as rewriting an expression they capture would change it. A `break` in an
# argument of those isn't seen.
loop_code_calls <- c(
  "{",
  "(",
  "if",
  "switch",
  "&&",
  "||",
  "<-",
  "=",
  "<<-",
  "try",
  "tryCatch",
  "withCallingHandlers",
  "suppressWarnings",
  "suppressMessages",
  "invisible",
  "identity"
)

# Whether `head` is `withr::with_*`.
is_withr_call <- function(head) {
  is.call(head) &&
    length(head) == 3L &&
    identical(head[[1L]], as.symbol("::")) &&
    identical(head[[2L]], as.symbol("withr")) &&
    is.symbol(head[[3L]]) &&
    startsWith(as.character(head[[3L]]), "with_")
}

# Precede each `break` in `x` that leaves the loop `x` is in by `count`.
rewrite_breaks <- function(x, count) {
  if (!is.call(x)) {
    return(x)
  }
  head <- x[[1L]]
  # The condition of `if` and `while` and the `EXPR` of `switch()` are the
  # operand of covr's own call, which returns it.
  if (is_decision_call(x)) {
    x[4L] <- list(rewrite_breaks(x[[4L]], count))
    return(x)
  }
  name <- base_call_name(head)
  if (identical(name, "break") && length(x) == 1L) {
    return(call("{", count, x))
  }
  if (identical(name, "bquote") && !is.null(quotation_name(head))) {
    quotation <- quotation_call(x)
    # With `where`, `.()` is evaluated in another environment, where a
    # `break` doesn't leave this loop.
    if (is.null(quotation) || quotation$where) {
      return(x)
    }
    for (i in seq_along(x)[-1L]) {
      if (is_missing_arg(x[[i]])) {
        next
      }
      x[i] <- list(
        if (i %in% quotation$quoted) {
          rewrite_unquotes(x[[i]], count, quotation$splice)
        } else {
          rewrite_breaks(x[[i]], count)
        }
      )
    }
    return(x)
  }
  if (!is.null(name) && name == "for") {
    # Only a `break` in the sequence of a nested `for` leaves this loop.
    if (length(x) >= 3L && !is_missing_arg(x[[3L]])) {
      x[3L] <- list(rewrite_breaks(x[[3L]], count))
    }
    return(x)
  }
  if (!is_withr_call(head) && !(!is.null(name) && name %in% loop_code_calls)) {
    return(x)
  }
  for (i in seq_along(x)) {
    if (!is_missing_arg(x[[i]])) {
      x[i] <- list(rewrite_breaks(x[[i]], count))
    }
  }
  x
}

# Whether `x` is a call that `branch_call()` or `trace_switch()` added around
# a condition or `EXPR`, which is its fourth element.
is_decision_call <- function(x) {
  length(x) >= 4L &&
    (identical(x[[1L]], as.symbol(".Call")) ||
      identical(x[[1L]], base_call(".Call"))) &&
    (identical(x[[2L]], covr_call("covr_branch")) ||
      identical(x[[2L]], covr_call("covr_switch")))
}

# `bquote()` traverses its quoted expression, evaluating only the argument
# of each `.()` (and `..()` if `splice` is `TRUE`) in the caller. Leave the
# rest (including quoted breaks) alone.
rewrite_unquotes <- function(x, count, splice) {
  if (is_unquote_call(x, splice)) {
    if (length(x) > 1L && !is_missing_arg(x[[2L]])) {
      x[2L] <- list(rewrite_breaks(x[[2L]], count))
    }
  } else if (is.call(x) || is.pairlist(x)) {
    for (i in seq_along(x)) {
      if (!is_missing_arg(x[[i]])) {
        x[i] <- list(rewrite_unquotes(x[[i]], count, splice))
      }
    }
  }
  x
}

# Whether `x` is a call `bquote()` evaluates the argument of, `.()` or, if it
# splices, `..()`.
is_unquote_call <- function(x, splice) {
  is.call(x) &&
    (identical(x[[1L]], as.symbol(".")) ||
      (isTRUE(splice) && identical(x[[1L]], as.symbol(".."))))
}

# Positions that are quoted, and for `bquote()` whether `..()` is spliced.
# Match positions rather than expressions so even `...` is never evaluated.
quotation_call <- function(x) {
  name <- quotation_name(x[[1L]])
  if (is.null(name) || length(x) < 2L) {
    return(NULL)
  }
  if (name %in% c("quote", "expression", "alist")) {
    return(list(quoted = seq_along(x)[-1L], where = FALSE))
  }
  if (!name %in% c("bquote", "substitute")) {
    return(NULL)
  }
  fun <- if (name == "bquote") base::bquote else args(base::substitute)
  positions <- x
  positions[-1L] <- as.list(seq_along(x)[-1L])
  # Only to find the positions: R would warn again about partial matches.
  matched <- suppressWarnings(
    tryCatch(match.call(fun, positions), error = function(e) NULL)
  )
  if (is.null(matched)) {
    return(NULL)
  }
  matched <- as.list(matched)
  splice <- if (name == "bquote") {
    !is.null(matched$splice) && identical(x[[matched$splice]], TRUE)
  }
  list(quoted = matched$expr, splice = splice, where = !is.null(matched$where))
}

# The name of the quotation function `head` calls, unless it is a symbol that
# the function being traced masks, e.g. with its own `quote()`.
quotation_name <- function(head) {
  name <- base_call_name(head)
  if (is.symbol(head) && !is.null(name) && is_masked(name)) {
    return(NULL)
  }
  name
}

# Whether `name` is not the function of base R where the function being traced
# is defined (see `trace_calls()`).
is_masked <- function(name) {
  env <- the$trace_env
  if (is.null(env)) {
    return(FALSE)
  }
  fun <- get0(name, env, mode = "function")
  !is.null(fun) && !identical(fun, get(name, baseenv(), mode = "function"))
}

# The name of the function `head` calls, if it is a symbol or `base::` one.
base_call_name <- function(head) {
  if (is.symbol(head)) {
    return(as.character(head))
  }
  if (
    is.call(head) &&
      length(head) == 3L &&
      (identical(head[[1L]], as.symbol("::")) ||
        identical(head[[1L]], as.symbol(":::"))) &&
      identical(head[[2L]], as.symbol("base")) &&
      is.symbol(head[[3L]])
  ) {
    as.character(head[[3L]])
  }
}

# A call counting arm `i` of the decision `key` in C, like a trace (see
# `count_call()`), under the key `"<key>\r<i>"`. A negative `i` takes a count
# of arm `-i` back. `new_branch()` registers the keys.
arm_count <- function(key, i) {
  count_call(paste0(key, "\r", i))
}

arm_keys <- function(key, n) {
  paste0(key, "\r", c(seq_len(n), -seq_len(n)))
}

# Whether keys are those of arms held in C (see `arm_count()`): a key ends in
# a carriage return and an arm, which can be negative. The key of a decision
# and of a trace can contain a carriage return in their file name.
is_arm_key <- function(keys) {
  grepl("\r-?[0-9]+$", keys)
}

# Add the counts of arms held in C, named by their `arm_count()` keys, to the
# values of their decisions. A `break` takes back an `"exit"` that is counted
# after its loop, so a value is negative while a `break` is leaving its loop,
# if counts are added in between. It is only clamped to zero where values are
# presented, see `clamp_branches()`.
add_arm_counts <- function(counts) {
  branches <- .counters$branches
  if (is.null(branches)) {
    return(invisible())
  }
  keys <- names(counts)
  arms <- as.integer(sub("^.*\r", "", keys))
  keys <- sub("\r-?[0-9]+$", "", keys)
  for (j in seq_along(counts)) {
    entry <- branches[[keys[[j]]]]
    if (is.null(entry)) {
      next
    }
    i <- arms[[j]]
    entry$value[[abs(i)]] <- entry$value[[abs(i)]] + sign(i) * counts[[j]]
    branches[[keys[[j]]]] <- entry
  }
  invisible()
}

# The decisions `branches` (from `as_branch_list()`) with their values not
# below zero, for the coverage object.
clamp_branches <- function(branches) {
  if (is.null(branches)) {
    return(NULL)
  }
  lapply(branches, function(entry) {
    entry$value <- pmax(entry$value, 0)
    entry
  })
}

# Each arm of a `switch()` counts its branch in C before it is evaluated. Arms
# that fall through to the next arm (`a = , b = 2`) share its branch, as they
# can't be told apart without re-implementing the matching of `switch()`. A
# `switch()` without a default gets one, `covr:::count_invisible(arm)`, which
# counts the "no match" branch and returns `invisible(NULL)` like a `switch()`
# without a match.
trace_switch <- function(traced, x, src_ref, parent_functions) {
  arms <- as.list(x)[-(1:2)]
  n <- length(arms)
  if (n == 0L) {
    return(traced)
  }
  # A last arm without a body has no code to count it. A splice can also
  # supply the selector, and `.Call()` would expand a bare `...` selector.
  empty <- vlapply(arms, is_missing_arg)
  if (
    empty[[n]] ||
      is_missing_arg(x[[2L]]) ||
      is_unknown_arm(x[[2L]]) ||
      any(vlapply(arms, is_unknown_arm))
  ) {
    return(traced)
  }

  arm_names <- names(arms) %||% character(n)
  named <- nzchar(arm_names)
  arm_labels <- arm_names
  arm_labels[!named] <- if (any(named)) "<default>" else which(!named)

  # Each arm with a body ends a group of arms sharing a branch.
  group <- cumsum(c(1L, !empty[-n]))
  labels <- vcapply(split(arm_labels, group), paste, collapse = ", ")

  # Another unnamed arm would be a second default for a character `EXPR`, so
  # a default is only added if there is none, or if all arms are unnamed and
  # there are two or more of them, which a character `EXPR` can't select.
  add_default <- all(named) || (!any(named) && n >= 2L)
  if (add_default) {
    labels <- c(labels, "<no match>")
  }
  key <- new_branch(src_ref, parent_functions, unname(labels))
  miss <- paste0(key, "\r", length(labels))

  for (i in which(!empty)) {
    traced[[i + 2L]] <- call(
      "if",
      TRUE,
      call(
        "{",
        arm_count(key, group[[i]]),
        traced[[i + 2L]]
      )
    )
  }
  if (add_default) {
    # The added default only catches a numeric `EXPR` of `n + 1`, so
    # `covr_switch()` (src/count.c) counts the other numbers that select no
    # arm.
    traced[[2L]] <- decision_call("covr_switch", miss, traced[[2L]], n, list(x))
    traced <- as.call(c(
      as.list(traced),
      list(as.call(list(covr_call("count_invisible"), miss)))
    ))
  }
  traced
}

# The code covr adds to a package, the counters and the loader hooks (see
# `add_hooks()`), qualifies every function it calls, in case the package masks
# it (#807): `covr:::name` for covr's, constructed by hand like in
# `trace_calls()` to avoid a NOTE from R CMD check, and `base::name` for base
# R's.
covr_call <- function(name) {
  call(":::", as.symbol("covr"), as.symbol(name))
}

base_call <- function(name) {
  call("::", as.symbol("base"), as.symbol(name))
}

is_missing_arg <- function(x) {
  identical(x, quote(expr = ))
}

# Whether the arm `x` of a `switch()` stands for arms that aren't in its code:
# `...` or a `!!!` splice.
is_unknown_arm <- function(x) {
  is_dots(x) || is_splice(x)
}

# Whether `x` is a bare `...`, which `.Call()` would expand into its arguments.
is_dots <- function(x) {
  identical(x, as.symbol("..."))
}

new_branch <- function(src_ref, parent_functions, labels) {
  key <- key(src_ref, scope = the$scope)
  if (is.null(.counters$branches)) {
    .counters$branches <- new.env(parent = emptyenv())
  }
  branches <- .counters$branches
  # Keep the counts of a decision that already exists, as in `new_counter()`.
  value <- branches[[key]]$value
  if (length(value) != length(labels)) {
    value <- numeric(length(labels))
  }
  branches[[key]] <- list(
    srcref = counter_srcref(src_ref),
    functions = parent_functions,
    labels = labels,
    value = value
  )
  register_count(arm_keys(key, length(labels)))
  key
}

# The branch `if` or `while` takes for a condition other than `TRUE` or
# `FALSE`, e.g. a number, a string such as `"true"` or a factor, or `NA` if it
# signals an error, which `covr_branch()` calls R for. Nothing is recorded for
# conditions that `if` rejects, which signal their own errors and warnings. A
# condition whose length isn't one is an error since R 4.2.0, and before that
# only a warning, but `if` here would be in covr's code, which R CMD check of
# covr makes abort with `_R_CHECK_LENGTH_1_CONDITION_`, so nothing is recorded
# for it. `unclass()` avoids dispatching `length()`.
branch_index <- function(cond) {
  tryCatch(
    if (length(unclass(cond)) != 1L) {
      NA_integer_
    } else {
      suppressWarnings(if (cond) 1L else 2L)
    },
    error = function(e) NA_integer_
  )
}

# Counts the arm `arm` (an `arm_count()` key) and returns `invisible(NULL)`,
# like the loop it ends or a `switch()` without a match.
count_invisible <- function(arm) {
  .Call(covr_count, arm)
  invisible(NULL)
}

# Get R's own (localized) factor warning for `covr_switch()` to signal
# with the original switch call. Don't evaluate the original selector twice.
switch_factor_warning <- function(expr) {
  tryCatch(switch(expr, NULL), warning = conditionMessage)
}

# Set the counts of the decisions of `scope`, or of all of them, to zero. Values
# below zero are the corrections that `break`s of loops that haven't counted
# their `"exit"` yet have taken back (see `trace_for()`), which `keep_pending`
# keeps, so a reset while a `break` is leaving a loop doesn't count an exit.
zero_branches <- function(scope = NULL, keep_pending = FALSE) {
  branches <- .counters$branches
  if (is.null(branches)) {
    return()
  }
  keys <- ls(branches, all.names = TRUE)
  if (!is.null(scope)) {
    keys <- keys[in_scope(keys, scope)]
  }
  for (key in keys) {
    value <- branches[[key]]$value
    branches[[key]]$value[] <- if (keep_pending) pmin(value, 0) else 0
  }
}

# The decisions as a list sorted by key, or `NULL` if there are none.
as_branch_list <- function(x) {
  if (!length(x)) {
    return(NULL)
  }
  x <- as.list(x, all.names = TRUE)
  x[order(names(x))]
}

# Sum the counts of decisions in both `into` and `from`, and append the others.
merge_branches <- function(into, from) {
  into <- as_branch_list(into)
  from <- as_branch_list(from)
  if (is.null(into) || is.null(from)) {
    return(into %||% from)
  }
  idx <- match(names(from), names(into))
  for (i in which(!is.na(idx))) {
    j <- idx[[i]]
    if (length(into[[j]]$value) == length(from[[i]]$value)) {
      into[[j]]$value <- into[[j]]$value + from[[i]]$value
    }
  }
  added <- is.na(idx)
  as_branch_list(c(into, from[added]))
}

# The file names of the srcrefs of a list of traces or decisions.
srcref_filenames <- function(x) {
  vcapply(x, function(x) {
    get_source_filename(x$srcref, full.names = TRUE)
  })
}

# The identity of the file of each srcref of a list of traces or decisions: the
# path that merges traces (see `key()`), which is the same for aliases of a
# file, e.g. through a symbolic link, and differs for files of the same name
# sourced from different directories.
srcref_files <- function(x) {
  cache <- new.env(parent = emptyenv())
  vcapply(x, function(x) {
    srcfile <- attr(x$srcref, "srcfile")
    filename <- srcfile$filename
    if (!is_string(filename) || !isTRUE(srcfile$isFile)) {
      return(if (is_string(filename)) filename else "")
    }
    id <- paste(filename, srcfile$wd %||% "", sep = "\r")
    cache[[id]] %||% (cache[[id]] <- source_path(filename, srcfile$wd))
  })
}

# Name the files of `traces` and `branches` that have the same relative name
# but are different files, e.g. coverage that was measured in different
# directories, by their absolute paths, so that results for the files in one
# (see `tally_coverage()`) don't merge them. Returns a list with the new
# `traces` and `branches`.
separate_sources <- function(traces, branches) {
  refs <- c(
    lapply(traces, `[[`, "srcref"),
    lapply(branches, `[[`, "srcref")
  )
  entry <- lapply(refs, function(ref) list(srcref = ref))
  srcfiles <- lapply(refs, attr, "srcfile")
  relative <- vlapply(srcfiles, function(x) {
    isTRUE(x$isFile) && is_string(x$filename) && !is_absolute_path(x$filename)
  })
  if (!any(relative)) {
    return(list(traces = traces, branches = branches))
  }
  paths <- character(length(refs))
  paths[relative] <- srcref_files(entry[relative])
  names <- vcapply(srcfiles[relative], `[[`, "filename")
  ambiguous <- tapply(paths[relative], names, function(x) {
    length(unique(x)) > 1L
  })
  change <- which(relative)[ambiguous[names] %in% TRUE]
  for (i in change) {
    attr(refs[[i]], "srcfile") <- srcfilealias(paths[[i]], srcfiles[[i]])
  }
  n <- length(traces)
  for (i in change) {
    if (i <= n) {
      traces[[i]]$srcref <- refs[[i]]
    } else {
      branches[[i - n]]$srcref <- refs[[i]]
    }
  }
  list(traces = traces, branches = branches)
}

# Keep the decisions in `branches` that contain one of the traces in
# `counters`, e.g. the trace of the condition of an `if`, so subsetting a
# coverage object (see `[.coverage`) subsets its branches too.
subset_branches <- function(branches, counters) {
  if (!length(branches) || !length(counters)) {
    return(branches[0])
  }
  position <- function(refs, line, byte) {
    vapply(
      refs,
      function(x) {
        # Decisions in a `for` sequence share the counter of its `forcond`.
        ref <- attr(x$srcref, "forcond") %||% x$srcref
        ref[[line]] * 1e6 + ref[[byte]]
      },
      0
    )
  }
  counter_files <- srcref_files(counters)
  counter_start <- position(counters, 1L, 2L)
  counter_end <- position(counters, 3L, 4L)
  # Only the traces of the same file are compared, which is much faster for
  # many files
  by_file <- split(seq_along(counters), counter_files)
  files <- srcref_files(branches)
  start <- position(branches, 1L, 2L)
  end <- position(branches, 3L, 4L)
  file_index <- match(files, names(by_file))
  keep <- vlapply(seq_along(branches), function(i) {
    if (is.na(file_index[[i]])) {
      return(FALSE)
    }
    j <- by_file[[file_index[[i]]]]
    any(
      counter_start[j] >= start[[i]] & counter_end[j] <= end[[i]],
      na.rm = TRUE
    )
  })
  branches[keep]
}

# Drop the decisions in `branches` whose first line is excluded in `excl`
# (from `normalize_exclusions()`), or whose function matches one of
# `function_exclusions`.
exclude_branches <- function(branches, excl, function_exclusions = NULL) {
  if (!length(branches)) {
    return(branches)
  }
  files <- normalize_path(srcref_filenames(branches))
  lines <- vapply(branches, function(x) x$srcref[[1L]], integer(1))
  excluded <- vlapply(seq_along(branches), function(i) {
    file_excl <- excl[[files[[i]]]]
    !is.null(file_excl) &&
      (identical(file_excl, Inf) || lines[[i]] %in% file_excl)
  })
  if (length(function_exclusions)) {
    functions <- vcapply(branches, function(x) x$functions[1L])
    for (pattern in function_exclusions) {
      matched <- rex::re_matches(functions, pattern)
      excluded <- excluded | (!is.na(matched) & matched)
    }
  }
  branches[!excluded]
}

# One row for each branch, see `tally_coverage()`.
tally_branches <- function(x) {
  branches <- attr(x, "branches")
  if (!length(branches)) {
    return(data.frame(
      filename = character(),
      functions = character(),
      line = integer(),
      column = integer(),
      branch = integer(),
      label = character(),
      value = numeric(),
      stringsAsFactors = FALSE
    ))
  }
  n <- vapply(branches, function(x) length(x$value), integer(1))
  idx <- rep(seq_along(branches), n)
  filenames <- to_relative_path(srcref_filenames(branches), attr(x, "root"))
  df <- data.frame(
    filename = filenames[idx],
    functions = vcapply(branches, function(x) x$functions[1L])[idx],
    line = vapply(branches, function(x) x$srcref[[1L]], integer(1))[idx],
    column = vapply(branches, function(x) x$srcref[[5L]], integer(1))[idx],
    branch = sequence(n),
    label = unlist(lapply(branches, `[[`, "labels"), use.names = FALSE),
    value = unlist(lapply(branches, `[[`, "value"), use.names = FALSE),
    stringsAsFactors = FALSE
  )
  df <- df[order(df$filename, df$line, df$column, df$branch), ]
  rownames(df) <- NULL
  df
}

# The index of each decision (`if`, `switch()`, `for` or `while`) among those
# on its line, from zero in the order they start, for the branches `df` from
# `tally_branches()` (which sorts them by file, line and column). This is the
# "block" of LCOV and Coveralls.
branch_blocks <- function(df) {
  id <- paste(df$filename, df$line, df$column, sep = "\r")
  decision <- match(id, unique(id))
  line <- paste(df$filename, df$line, sep = "\r")
  decision - decision[match(line, line)]
}

# The number of branches taken and the total number of branches on each line
# with branches, from the branches `df` from `tally_branches()`.
line_branch_totals <- function(df) {
  if (!NROW(df)) {
    return(data.frame(
      filename = character(),
      line = integer(),
      taken = integer(),
      total = integer(),
      stringsAsFactors = FALSE
    ))
  }
  taken <- aggregate(
    cbind(taken = value > 0, total = 1L) ~ filename + line,
    data = df,
    FUN = sum
  )
  taken[order(taken$filename, taken$line), ]
}
