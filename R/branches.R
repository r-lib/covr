#' Branch coverage
#'
#' By setting `options(covr.branch_coverage = TRUE)` before measuring
#' coverage, covr also records which branches of each `if`, `switch()`, `for`
#' and `while` in R code were taken. Line and expression coverage are the same
#' as without it. Branch coverage is experimental: what counts as a branch, and
#' how branches are stored and reported, may change.
#'
#' The option is read when the code is instrumented, so it has no cost when it
#' is not set. When it is set, every `if`, `switch()`, `for` and `while` that
#' runs calls functions of covr, which makes the code slower.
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
#'   arms in `...`, or with an argument spliced with rlang's `!!!`, has no
#'   branches.
#' * A `for` or `while` loop has two branches, `"body"` and `"exit"`. `"body"`
#'   is taken each time the loop enters its body, and `"exit"` is taken when
#'   the loop finishes normally (for `while`, when its condition is `FALSE`;
#'   for `for`, when it finishes its sequence without exiting via `break`,
#'   `return()` or an error). A loop that runs at least once and finishes
#'   normally takes both branches; a loop whose body never runs misses
#'   `"body"`, and a loop that always exits early via `break`, `return()` or an
#'   error misses `"exit"`. For `for` loops, `break` is tracked statically in
#'   the loop body (outside nested loops, functions, and base or `rlang`
#'   quoting calls), so dynamic breaks such as `eval(quote(break))` are not
#'   detected as early exits, and custom non-standard evaluation calls that
#'   capture `break` without evaluating it may see the rewritten expression.
#'
#' `&&`, `||`, `repeat` and `while (TRUE)` loops have no branches, nor does
#' compiled code.
#'
#' If the line where an `if`, `switch()`, `for` or `while` starts is excluded,
#' e.g. with `# nocov` (see [exclusions]), all its branches are excluded too.
#'
#' @section Results:
#'
#' The branches are in the `branches` attribute of the coverage object, a list
#' with an element for each `if`, `switch()`, `for` and `while`, named like the
#' elements of the coverage object (see [coverage]). Each is a list with the
#' `srcref` of the `if`, `switch()`, `for` or `while`, its `functions`, the
#' `labels` of its branches, and `value`, the number of times each branch was
#' taken. Use `tally_coverage(by = "branch")` for a data frame with one row for
#' each branch, and `percent_coverage(by = "branch")` for the percentage of
#' branches taken.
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
# Each decision (an `if`, `switch`, `for` or `while` call) has an entry in the
# environment `.counters$branches`, keyed like a counter by the srcref of the
# decision, holding its `srcref`, `functions`, the `labels` of its branches and
# their counts in `value`. The `branches` element of the counters is handled
# like their `tests` element: it is saved in trace files, merged by
# `merge_coverage()`, and becomes the `branches` attribute of the coverage
# object.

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

# `if (cond)` becomes `if (covr:::branch(key, cond))`, which also counts the
# implicit `else` of an `if` without one.
trace_if <- function(traced, src_ref, parent_functions) {
  key <- new_branch(src_ref, parent_functions, c("TRUE", "FALSE"))
  traced[[2L]] <- as.call(list(covr_call("branch"), key, traced[[2L]]))
  traced
}

# `while (cond) body` becomes `while (covr:::branch(key, cond)) body`, counting
# `"body"` (1L) each time `cond` is truthy and `"exit"` (2L) when `cond` is
# falsy (normal termination, not `break`, `return()` or an error). A literal
# `while (TRUE)` loop has no unreachable `"exit"` branch, like `repeat`.
trace_while <- function(traced, x, src_ref, parent_functions) {
  if (isTRUE(x[[2L]])) {
    return(traced)
  }
  key <- new_branch(src_ref, parent_functions, c("body", "exit"))
  traced[[2L]] <- as.call(list(covr_call("branch"), key, traced[[2L]]))
  traced
}

# `for (var in seq) body` counts `"body"` (1L) at the start of each iteration
# and `"exit"` (2L) when the loop finishes its sequence without `break`,
# `return()` or an error. Direct `break` calls in `body` (outside nested loops,
# functions and base/`rlang` quoting calls) are rewritten to notify
# `branch_for_break(key)` before breaking, keyed by a weak reference to the
# calling frame so nested loops, recursion and `tryCatch(..., finally = ...)` do
# not collide and aborted breaks do not retain frames. When `body` contains a
# `break`, completing an iteration or hitting `next` clears any stale break mark
# from a `finally` handler that overrode `break` with `next` or an in-loop
# restart. `branch_for_exit(key)` returns `invisible(NULL)` like `for`.
trace_for <- function(traced, src_ref, parent_functions) {
  key <- new_branch(src_ref, parent_functions, c("body", "exit"))
  rewritten <- rewrite_for_breaks(traced[[4L]], key)
  exit_call <- as.call(list(covr_call("branch_for_exit"), key))
  if (rewritten$has_break) {
    enter_call <- as.call(list(covr_call("branch_for_enter"), key))
    traced[[4L]] <- call(
      "{",
      as.call(list(covr_call("branch_arm"), key, 1L)),
      rewritten$expr,
      enter_call
    )
    call("{", enter_call, traced, exit_call)
  } else {
    traced[[4L]] <- call(
      "{",
      as.call(list(covr_call("branch_arm"), key, 1L)),
      rewritten$expr
    )
    call("{", traced, exit_call)
  }
}

rewrite_for_breaks <- function(x, key) {
  has_break <- FALSE
  has_next <- FALSE
  break_call <- as.call(list(covr_call("branch_for_break"), key))
  clear_call <- as.call(list(covr_call("branch_for_enter"), key))

  expr <- walk_for_body(
    x,
    on_break = function(e) {
      has_break <<- TRUE
      call("{", break_call, e)
    },
    on_next = function(e) {
      has_next <<- TRUE
      e
    }
  )
  if (has_break && has_next) {
    expr <- walk_for_body(
      expr,
      on_next = function(e) call("{", clear_call, e)
    )
  }
  list(expr = expr, has_break = has_break)
}

walk_for_body <- function(x, on_break = NULL, on_next = NULL) {
  walk <- function(expr) {
    if (!is.call(expr)) {
      return(expr)
    }
    head <- expr[[1L]]
    if (is.symbol(head) && length(expr) == 1L) {
      sym <- as.character(head)
      if (sym == "break" && !is.null(on_break)) {
        return(on_break(expr))
      }
      if (sym == "next" && !is.null(on_next)) {
        return(on_next(expr))
      }
    }
    base_name <- base_call_name(head)
    if (!is.null(base_name)) {
      if (
        base_name %in%
          c(
            "while",
            "repeat",
            "function",
            "~",
            "quote",
            "substitute",
            "expression",
            "alist"
          )
      ) {
        return(expr)
      }
      if (base_name == "for") {
        # A `break` or `next` in a nested `for`'s sequence expression targets
        # the outer loop, whereas one in its body targets the nested `for`.
        if (length(expr) >= 3L && !is_missing_arg(expr[[3L]])) {
          expr[3L] <- list(walk(expr[[3L]]))
        }
        return(expr)
      }
      if (base_name == "bquote") {
        return(walk_bquote(expr, walk))
      }
    }
    rlang_name <- pkg_call_name(head, "rlang")
    if (!is.null(rlang_name)) {
      if (rlang_name %in% c("expr", "exprs", "quo", "quos", "qq_show")) {
        return(walk_rlang_defuse(expr, walk))
      }
      if (rlang_name %in% c("enquo", "enquos", "enexpr", "enexprs")) {
        return(expr)
      }
    }
    for (i in seq_along(expr)) {
      if (!is_missing_arg(expr[[i]])) {
        expr[i] <- list(walk(expr[[i]]))
      }
    }
    expr
  }
  walk(x)
}

pkg_call_name <- function(head, pkg) {
  if (
    is.call(head) &&
      length(head) == 3L &&
      (identical(head[[1L]], as.symbol("::")) ||
        identical(head[[1L]], as.symbol(":::"))) &&
      identical(head[[2L]], as.symbol(pkg)) &&
      is.symbol(head[[3L]])
  ) {
    as.character(head[[3L]])
  }
}

base_call_name <- function(head) {
  if (is.symbol(head)) {
    as.character(head)
  } else {
    pkg_call_name(head, "base")
  }
}

# Match the arguments of `bquote(expr, where = parent.frame(), splice = FALSE)`
# without mutating or reordering the call.
match_bquote_args <- function(expr) {
  n <- length(expr)
  if (n < 2L) {
    return(NULL)
  }
  nms <- names(expr)
  if (is.null(nms)) {
    nms <- character(n)
  }
  formals <- c("expr", "where", "splice")
  matched <- integer(3L)
  used <- rep(FALSE, n)
  used[[1L]] <- TRUE

  for (i in 2L:n) {
    nm <- nms[[i]]
    if (nzchar(nm)) {
      m <- match(nm, formals)
      if (!is.na(m)) {
        if (matched[[m]] != 0L) {
          return(NULL)
        }
        matched[[m]] <- i
        used[[i]] <- TRUE
      }
    }
  }
  unmatched <- which(matched == 0L)
  for (i in which(!used & nzchar(nms))) {
    m <- pmatch(nms[[i]], formals[unmatched])
    if (is.na(m)) {
      return(NULL)
    }
    matched[[unmatched[[m]]]] <- i
    unmatched <- unmatched[-m]
    used[[i]] <- TRUE
  }
  for (i in which(!used)) {
    if (length(unmatched) == 0L) {
      return(NULL)
    }
    matched[[unmatched[[1L]]]] <- i
    unmatched <- unmatched[-1L]
  }
  list(
    expr_idx = if (matched[[1L]] != 0L) matched[[1L]],
    splice_idx = if (matched[[3L]] != 0L) matched[[3L]]
  )
}

walk_bquote <- function(expr, walk) {
  args <- match_bquote_args(expr)
  if (is.null(args)) {
    return(expr)
  }
  splice <- !is.null(args$splice_idx) && isTRUE(expr[[args$splice_idx]])
  walk_quoted <- function(e, in_call = FALSE) {
    if (!is.null(e) && is.pairlist(e)) {
      out <- as.list(e)
      for (i in seq_along(out)) {
        if (!is_missing_arg(out[[i]])) {
          out[i] <- list(walk_quoted(out[[i]], in_call = FALSE))
        }
      }
      return(as.pairlist(out))
    }
    if (!is.call(e)) {
      return(e)
    }
    if (is.symbol(e[[1L]])) {
      op <- as.character(e[[1L]])
      if (op == "." || (splice && in_call && op == "..")) {
        if (length(e) >= 2L && !is_missing_arg(e[[2L]])) {
          e[2L] <- list(walk(e[[2L]]))
        }
        return(e)
      }
    }
    for (i in seq_along(e)) {
      if (!is_missing_arg(e[[i]])) {
        e[i] <- list(walk_quoted(e[[i]], in_call = TRUE))
      }
    }
    e
  }
  for (i in seq_along(expr)[-1L]) {
    if (is_missing_arg(expr[[i]])) {
      next
    }
    if (identical(i, args$expr_idx)) {
      expr[i] <- list(walk_quoted(expr[[i]], in_call = FALSE))
    } else {
      expr[i] <- list(walk(expr[[i]]))
    }
  }
  expr
}

walk_rlang_defuse <- function(expr, walk) {
  walk_quoted <- function(e) {
    if (!is.null(e) && is.pairlist(e)) {
      out <- as.list(e)
      for (i in seq_along(out)) {
        if (!is_missing_arg(out[[i]])) {
          out[i] <- list(walk_quoted(out[[i]]))
        }
      }
      return(as.pairlist(out))
    }
    if (!is.call(e)) {
      return(e)
    }
    if (
      length(e) == 2L &&
        identical(e[[1L]], as.symbol("!")) &&
        is.call(e[[2L]]) &&
        length(e[[2L]]) == 2L &&
        identical(e[[2L]][[1L]], as.symbol("!"))
    ) {
      inner <- e[[2L]][[2L]]
      if (
        is.call(inner) &&
          length(inner) == 2L &&
          identical(inner[[1L]], as.symbol("!"))
      ) {
        if (!is_missing_arg(inner[[2L]])) {
          e[[2L]][[2L]][2L] <- list(walk(inner[[2L]]))
        }
      } else if (!is_missing_arg(inner)) {
        e[[2L]][2L] <- list(walk(inner))
      }
      return(e)
    }
    for (i in seq_along(e)) {
      if (!is_missing_arg(e[[i]])) {
        e[i] <- list(walk_quoted(e[[i]]))
      }
    }
    e
  }
  for (i in seq_along(expr)[-1L]) {
    if (!is_missing_arg(expr[[i]])) {
      expr[i] <- list(walk_quoted(expr[[i]]))
    }
  }
  expr
}

# Each arm of a `switch()` counts its branch before it is evaluated. Arms that
# fall through to the next arm (`a = , b = 2`) share its branch, as they can't
# be told apart without re-implementing the matching of `switch()`. A
# `switch()` without a default gets one, `covr:::branch_miss(key)`, which
# counts the "no match" branch and returns `invisible(NULL)` like a `switch()`
# without a match.
trace_switch <- function(traced, x, src_ref, parent_functions) {
  arms <- as.list(x)[-(1:2)]
  n <- length(arms)
  if (n == 0L) {
    return(traced)
  }
  # A last arm without a body has no code to count it, and the arms are
  # unknown if they are in `...` or spliced with `!!!`, which can also splice
  # into `EXPR` (`switch(!!!args)`).
  empty <- vlapply(arms, is_missing_arg)
  if (empty[[n]] || is_splice(x[[2L]]) || any(vlapply(arms, is_unknown_arm))) {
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

  for (i in which(!empty)) {
    traced[[i + 2L]] <- call(
      "if",
      TRUE,
      call(
        "{",
        as.call(list(covr_call("branch_arm"), key, group[[i]])),
        traced[[i + 2L]]
      )
    )
  }
  if (add_default) {
    # The added default only catches a numeric `EXPR` of `n + 1`, so
    # `branch_switch()` counts the other numbers that select no arm.
    traced[[2L]] <- as.call(list(
      covr_call("branch_switch"),
      key,
      traced[[2L]],
      n
    ))
    traced <- as.call(c(
      as.list(traced),
      list(as.call(list(covr_call("branch_miss"), key)))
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
  identical(x, as.symbol("...")) || is_splice(x)
}

new_branch <- function(src_ref, parent_functions, labels) {
  key <- paste0(scope_prefix(the$scope), key(src_ref))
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
    srcref = src_ref,
    functions = parent_functions,
    labels = labels,
    value = value
  )
  key
}

# Records which branch of an `if` is taken and returns `cond` unchanged, so
# `if` signals its own errors and warnings for conditions that are `NA`,
# have length zero or more than one, or can't be interpreted as logical.
# Nothing is recorded for these conditions, or if `cond` signals an error.
branch <- function(key, cond) {
  # Runs for every `if`, so the common case of `TRUE` or `FALSE` avoids
  # calling other closures, including `record_branch()`. Objects take the
  # slow path, as `length()` and `is.na()` would dispatch on their class,
  # which `if` doesn't.
  i <- if (
    is.logical(cond) && !is.object(cond) && length(cond) == 1L && !is.na(cond)
  ) {
    if (cond) 1L else 2L
  } else {
    branch_index(cond)
  }
  if (!is.na(i)) {
    branches <- .counters$branches
    entry <- branches[[key]]
    if (!is.null(entry)) {
      entry$value[[i]] <- entry$value[[i]] + 1
      branches[[key]] <- entry
    }
  }
  cond
}

# The branch `if` takes for a condition other than `TRUE` or `FALSE`, e.g. a
# number, a string such as `"true"` or a factor, or `NA` if it signals an
# error. A condition whose length isn't one is an error since R 4.2.0, and
# before that only a warning, but `if` here would be in covr's code, which R
# CMD check of covr makes abort with `_R_CHECK_LENGTH_1_CONDITION_`, so
# nothing is recorded for it. `unclass()` avoids dispatching `length()`.
branch_index <- function(cond) {
  if (length(unclass(cond)) != 1L) {
    return(NA_integer_)
  }
  tryCatch(
    suppressWarnings(if (cond) 1L else 2L),
    error = function(e) NA_integer_
  )
}

branch_arm <- function(key, i) {
  branches <- .counters$branches
  entry <- branches[[key]]
  if (!is.null(entry)) {
    entry$value[[i]] <- entry$value[[i]] + 1
    branches[[key]] <- entry
  }
  invisible()
}

consume_for_break <- function(key, frame) {
  for_breaks <- the$for_breaks
  if (is.null(for_breaks)) {
    return(FALSE)
  }
  entry <- for_breaks[[key]]
  if (is.null(entry)) {
    return(FALSE)
  }
  id <- address(frame)
  ref <- entry[[id]]
  if (is.null(ref)) {
    return(FALSE)
  }
  rm(list = id, envir = entry)
  if (length(entry) == 0L) {
    rm(list = key, envir = for_breaks)
  }
  identical(weakref_key(ref), frame)
}

cleanup_for_break_frame <- function(frame) {
  frames <- the$for_break_frames
  if (is.null(frames)) {
    return(invisible())
  }
  id <- address(frame)
  info <- frames[[id]]
  if (is.null(info)) {
    return(invisible())
  }
  rm(list = id, envir = frames)
  for_breaks <- the$for_breaks
  for (key in info$keys) {
    entry <- for_breaks[[key]]
    if (!is.null(entry) && !is.null(entry[[id]])) {
      rm(list = id, envir = entry)
      if (length(entry) == 0L) {
        rm(list = key, envir = for_breaks)
      }
    }
  }
  invisible()
}

branch_for_enter <- function(key) {
  for_breaks <- the$for_breaks
  if (!is.null(for_breaks) && !is.null(for_breaks[[key]])) {
    consume_for_break(key, parent.frame())
  }
  invisible()
}

branch_for_break <- function(key) {
  frame <- parent.frame()
  id <- address(frame)
  if (is.null(the$for_breaks)) {
    the$for_breaks <- new.env(hash = TRUE, parent = emptyenv())
  }
  entry <- the$for_breaks[[key]]
  if (is.null(entry)) {
    entry <- new.env(hash = TRUE, parent = emptyenv())
    the$for_breaks[[key]] <- entry
  }
  ref <- weakref(frame)
  entry[[id]] <- ref

  if (is.null(the$for_break_frames)) {
    the$for_break_frames <- new.env(hash = TRUE, parent = emptyenv())
  }
  info <- the$for_break_frames[[id]]
  if (is.null(info) || !identical(weakref_key(info$ref), frame)) {
    the$for_break_frames[[id]] <- list(ref = ref, keys = key)
    reg.finalizer(frame, cleanup_for_break_frame)
  } else if (!(key %in% info$keys)) {
    info$keys <- c(info$keys, key)
    the$for_break_frames[[id]] <- info
  }
  invisible()
}

branch_for_exit <- function(key) {
  if (!consume_for_break(key, parent.frame())) {
    branches <- .counters$branches
    entry <- branches[[key]]
    if (!is.null(entry)) {
      entry$value[[2L]] <- entry$value[[2L]] + 1
      branches[[key]] <- entry
    }
  }
  invisible(NULL)
}

clear_for_breaks <- function(scope = NULL) {
  if (is.null(scope)) {
    the$for_breaks <- NULL
    the$for_break_frames <- NULL
    return(invisible())
  }
  for_breaks <- the$for_breaks
  if (is.null(for_breaks)) {
    return(invisible())
  }
  keys <- ls(for_breaks, all.names = TRUE)
  rm(envir = for_breaks, list = keys[in_scope(keys, scope)])
  invisible()
}

branch_miss <- function(key) {
  record_branch(key, length(.counters$branches[[key]]$value))
  invisible(NULL)
}

# Counts the "no match" branch of a `switch()` with `n` arms and an added
# default for a non-character `EXPR` that selects no arm, e.g. `0` or `NA`,
# and returns `expr` unchanged. `switch()` itself finds whether it selects an
# arm, so `EXPR` is converted as `switch()` does it. An `EXPR` of `n + 1`
# selects the added default, which counts it. Only atomic vectors are
# checked, as other objects can't be inlined in the call.
branch_switch <- function(key, expr, n) {
  if (is.atomic(expr) && !is.character(expr)) {
    probe <- as.call(c(as.name("switch"), list(expr), rep(list(TRUE), n + 1L)))
    selected <- tryCatch(
      suppressWarnings(eval(probe, baseenv())),
      error = function(e) TRUE
    )
    if (is.null(selected)) {
      branch_miss(key)
    }
  }
  expr
}

record_branch <- function(key, i) {
  branches <- .counters$branches
  entry <- branches[[key]]
  if (!is.null(entry)) {
    entry$value[[i]] <- entry$value[[i]] + 1
    branches[[key]] <- entry
  }
  invisible()
}

zero_branches <- function(scope = NULL) {
  clear_for_breaks(scope)
  branches <- .counters$branches
  if (is.null(branches)) {
    return()
  }
  keys <- ls(branches, all.names = TRUE)
  if (!is.null(scope)) {
    keys <- keys[in_scope(keys, scope)]
  }
  for (key in keys) {
    branches[[key]]$value[] <- 0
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

# Keep the decisions in `branches` that contain one of the traces in
# `counters`, e.g. the trace of the condition of an `if`, so subsetting a
# coverage object (see `[.coverage`) subsets its branches too.
subset_branches <- function(branches, counters) {
  if (!length(branches) || !length(counters)) {
    return(branches[0])
  }
  position <- function(refs, line, byte) {
    vapply(refs, function(x) x$srcref[[line]] * 1e6 + x$srcref[[byte]], 0)
  }
  counter_files <- srcref_filenames(counters)
  counter_start <- position(counters, 1L, 2L)
  counter_end <- position(counters, 3L, 4L)
  # Only the traces of the same file are compared, which is much faster for
  # many files
  by_file <- split(seq_along(counters), counter_files)
  files <- srcref_filenames(branches)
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
