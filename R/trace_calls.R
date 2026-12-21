# Trace each call with a srcref attribute
#
# This function calls itself recursively so it can properly traverse the AST.
# @param x the call
# @param parent_functions the functions which this call is a child of.
# @param parent_ref argument used to set the srcref of the current call during
#   the recursion.
# @param impute_ref a function returning the srcref of the current call, if it
#   has no srcref of its own. It is only called to impute srcrefs for nested
#   conditionals, so the expressions in their branches get their own counters.
# @param forcond the line counter of a `for` sequence. Inside it, imputed
#   srcrefs locate branches but don't add line counters.
# @param unquote `NULL`, or whether `splice` is `TRUE` if `x` is the quoted
#   expression of a `bquote()`, where only `.()` (and `..()` when splicing) is
#   code.
# @seealso <https://adv-r.hadley.nz/expressions.html>
# @return a modified expression with count calls inserted before each previous
# call.
trace_calls <- function(
  x,
  parent_functions = NULL,
  parent_ref = NULL,
  impute_ref = NULL,
  forcond = NULL,
  unquote = NULL
) {
  record_tests <- isTRUE(getOption("covr.record_tests", FALSE))
  count <- function(key, val) {
    counter <- if (record_tests) {
      as.call(list(covr_call("count_and_record"), key))
    } else {
      count_call(key)
    }
    call("if", TRUE, call("{", counter, val))
  }

  if (is.null(parent_functions)) {
    parent_functions <- deparse(substitute(x))
  }
  recurse <- function(y) {
    lapply(y, trace_calls, parent_functions = parent_functions)
  }
  # Trace the argument `z` at position `i` of a call, unless `quotation` (from
  # `quotation_call()`) says that the call quotes it. Quoted code is only
  # traced as far as `bquote()` evaluates it, so it stays as written.
  trace_arg <- function(z, i, quotation, ...) {
    if (is.null(quotation) || !(i %in% quotation$quoted)) {
      trace_calls(z, parent_functions = parent_functions, ...)
    } else if (is.null(quotation$splice)) {
      z
    } else {
      trace_calls(
        z,
        parent_functions = parent_functions,
        unquote = quotation$splice,
        ...
      )
    }
  }
  # `ref` is a function returning the srcref of `y`. The srcrefs of the
  # components of `y` are only looked up in the parse data when a conditional
  # nested in them needs one, and then only once for all of them.
  recurse_imputed <- function(y, ref, quotation = NULL) {
    # Keep braceless patterns captured by quote() as written (#800): their
    # conditionals get no imputed srcrefs (see `trace_calls()`). Braces still
    # supply their own srcrefs, so quoted generated bodies are traced, and the
    # unquoted operands of a template are evaluated code.
    if (
      is.null(quotation) &&
        is.call(y) &&
        identical(base_call_name(y[[1L]]), "quote") &&
        (!is.symbol(y[[1L]]) || !"quote" %in% the$trace_bound)
    ) {
      old_suppress <- the$trace_suppress
      the$trace_suppress <- TRUE
      on.exit(the$trace_suppress <- old_suppress, add = TRUE)
    }
    if (is.null(ref)) {
      if (is.null(quotation)) {
        return(recurse(y))
      }
      return(Map(function(z, i) trace_arg(z, i, quotation), y, seq_along(y)))
    }
    refs <- NULL
    child_ref <- function(i) {
      force(i)
      function() {
        if (is.null(refs)) {
          refs <<- impute_child_srcrefs(y, ref()) %||% list()
        }
        if (i <= length(refs)) refs[[i]]
      }
    }
    Map(
      function(z, i) {
        trace_arg(
          z,
          i,
          quotation,
          impute_ref = child_ref(i),
          forcond = forcond
        )
      },
      y,
      seq_along(y)
    )
  }

  if (!is.null(unquote)) {
    # Everything but the code in `.()` is quoted: leave it as it is.
    quoted <- list(quoted = seq_along(x), splice = unquote)
    if (is.call(x) && !is_unquote_call(x, unquote)) {
      return(as.call(recurse_imputed(x, impute_ref, quoted)))
    }
    if (is.pairlist(x) && length(x) > 0L) {
      return(as.pairlist(recurse_imputed(as.list(x), impute_ref, quoted)))
    }
    if (!is.call(x)) {
      return(x)
    }
  }

  if (is.atomic(x) || is.name(x) || is.null(x)) {
    if (is.null(parent_ref)) {
      x
    } else {
      if (is_na(x) || is_brace(x)) {
        x
      } else {
        key <- new_counter(parent_ref, parent_functions) # nolint
        count(key, x)
      }
    }
  } else if (is.call(x)) {
    # Quoted syntax stays as written, except code with its own srcrefs and
    # the unquoted operands of a template, e.g. `.(if (x) a else b)` in
    # `bquote(quote(...))`, which are evaluated.
    suppress <- isTRUE(the$trace_suppress)
    if (
      suppress &&
        (!is.null(attr(x, "srcref")) || is_template_unquote(x))
    ) {
      suppress <- FALSE
      old_suppress <- the$trace_suppress
      the$trace_suppress <- FALSE
      on.exit(the$trace_suppress <- old_suppress, add = TRUE)
    }
    if (!suppress) {
      kind <- template_kind(x[[1L]])
      if (!is.null(kind)) {
        old_template <- the$trace_template
        the$trace_template <- kind
        on.exit(the$trace_template <- old_template, add = TRUE)
      }
    }
    # `impute_srcref()` only needs the srcref of conditionals, so `impute_ref()`
    # is not called for other calls.
    src_ref <- attr(x, "srcref")
    own_ref <- NULL
    if (is.null(src_ref) && !suppress && is_conditional_or_loop(x)) {
      own_ref <- parent_ref %||% (if (!is.null(impute_ref)) impute_ref())
      src_ref <- impute_srcref(x, own_ref)
    }
    if (
      is.null(src_ref) &&
        suppress &&
        !is.null(impute_ref) &&
        is_conditional_or_loop(x)
    ) {
      # A quoted conditional gets no counters, but the unquoted operands of a
      # template in it can still find their srcrefs.
      refs <- NULL
      child_ref <- function(i) {
        force(i)
        function() {
          if (is.null(refs)) {
            refs <<- impute_srcref(x, impute_ref()) %||% list()
          }
          if (i > length(refs) || is.null(refs[[i]])) {
            return(NULL)
          }
          # The srcref of `(i in seq)` is narrowed to `seq`.
          if (i == 3L && identical(x[[1L]], as.name("for"))) {
            return(impute_for_seq_srcref(refs[[i]]))
          }
          refs[[i]]
        }
      }
      return(as.call(Map(
        function(z, i) {
          trace_calls(
            z,
            parent_functions,
            impute_ref = child_ref(i),
            forcond = forcond
          )
        },
        x,
        seq_along(x)
      )))
    }
    # Quoted code in the sequence of a `for` loop is left as written, so it
    # gets no counters or branches of its own.
    quotation <- if (!is.null(forcond)) quotation_call(x)
    if (
      (identical(x[[1]], as.name("<-")) || identical(x[[1]], as.name("="))) && # nolint
        (is.call(x[[3]]) && identical(x[[3]][[1]], as.name("function")))
    ) {
      parent_functions <- c(parent_functions, as.character(x[[2]]))
    }

    # do not try to trace curly curly
    if (
      identical(x[[1]], as.name("{")) &&
        length(x) == 2 &&
        is.call(x[[2]]) &&
        identical(x[[2]][[1]], as.name("{"))
    ) {
      as.call(x)
    } else if (!is.null(src_ref)) {
      branches <- !is.null(own_ref) && isTRUE(getOption("covr.branch_coverage"))
      is_for <- branches && identical(x[[1L]], as.name("for"))
      if (branches && (is_for || !is.null(forcond))) {
        # Keep the single line counter for `(i in seq)`. Look up the narrower
        # span of `seq` only if there's a decision in it. Braces have their
        # own srcrefs and are traced as usual.
        trace_child <- function(z, ref, i) {
          if (is_for && i == 3L && is.call(z) && is.null(attr(z, "srcref"))) {
            seq <- trace_calls(
              z,
              parent_functions,
              impute_ref = function() impute_for_seq_srcref(ref),
              forcond = forcond %||% ref
            )
            if (!is.null(forcond)) {
              return(seq)
            }
            key <- new_counter(ref, parent_functions)
            if (is_splice(z)) {
              # The counter goes in the operand, see below.
              seq[[2L]][[2L]][[2L]] <- count(key, seq[[2L]][[2L]][[2L]])
              return(seq)
            }
            return(count(key, seq))
          }
          if (!is.null(forcond)) {
            return(trace_calls(
              z,
              parent_functions,
              impute_ref = function() ref,
              forcond = forcond
            ))
          }
          trace_calls(z, parent_functions, ref)
        }
        res <- as.call(Map(trace_child, x, src_ref, seq_along(x)))
      } else {
        res <- as.call(Map(
          trace_calls,
          x,
          src_ref,
          MoreArgs = list(parent_functions = parent_functions)
        ))
      }
      # The counters are `if` calls without `else`, so if the first branch of
      # an `if` with an `else` ends with one, `deparse()` writes code that
      # gives that `else` to the counter when it is parsed again (#776).
      if (is_if_else(x) && !is_brace_call(res[[3L]])) {
        res[[3L]] <- call("{", res[[3L]])
      }
      # Branch coverage is opt-in, and only changes the instrumentation when
      # it is enabled (#279).
      if (branches) {
        if (!is.null(forcond)) {
          attr(own_ref, "forcond") <- as.integer(forcond)
        }
        res <- trace_branches(res, x, own_ref, parent_functions)
      }
      res
    } else if (is_splice(x)) {
      # `!!!` splices into the call it is an argument of when the code is
      # quoted by rlang (e.g. `rlang::expr({ !!!body })` or
      # `switch(x, !!!arms)`), so a counter around it would get the spliced
      # expressions instead, e.g. leaving `switch()` a single arm (#809). The
      # counter goes in its operand, which runs when the code is quoted, or
      # when it is evaluated as three negations.
      key <- if (!is.null(parent_ref)) new_counter(parent_ref, parent_functions)
      res <- as.call(recurse_imputed(
        x,
        if (is.null(parent_ref)) impute_ref else function() parent_ref
      ))
      if (!is.null(key)) {
        res[[2L]][[2L]][[2L]] <- count(key, res[[2L]][[2L]][[2L]])
      }
      res
    } else if (!is.null(parent_ref)) {
      key <- new_counter(parent_ref, parent_functions)
      count(
        key,
        as.call(recurse_imputed(x, function() parent_ref, quotation))
      )
    } else {
      as.call(recurse_imputed(x, impute_ref, quotation))
    }
  } else if (is.function(x)) {
    # We cannot trace primitive functions
    if (is.primitive(x)) {
      return(x)
    }

    # The counters in a function that could bind `.Call` can't call it by name
    if (binds_dot_call(x)) {
      old_dot_call <- the$dot_call
      the$dot_call <- base_call(".Call")
      on.exit(the$dot_call <- old_dot_call)
    }

    fun_body <- body(x)
    # For `quotation_call()`, to know which functions the function masks.
    old_env <- the$trace_env
    the$trace_env <- environment(x)
    on.exit(the$trace_env <- old_env, add = TRUE)

    old_bound <- the$trace_bound
    old_suppress <- the$trace_suppress
    old_template <- the$trace_template
    the$trace_bound <- bound_quotation_names(x)
    the$trace_suppress <- NULL
    the$trace_template <- NULL
    on.exit(
      {
        the$trace_bound <- old_bound
        the$trace_suppress <- old_suppress
        the$trace_template <- old_template
      },
      add = TRUE
    )

    if (
      !is.null(attr(x, "srcref")) &&
        (is.symbol(fun_body) || !identical(fun_body[[1]], as.name("{")))
    ) {
      src_ref <- attr(x, "srcref")
      key <- new_counter(src_ref, parent_functions)
      fun_body <- count(
        key,
        trace_calls(
          fun_body,
          parent_functions,
          impute_ref = function() impute_body_srcref(src_ref)
        )
      )
    } else {
      fun_body <- trace_calls(fun_body, parent_functions)
    }

    # The default arguments of the base packages aren't traced (see
    # `instrument_base_r()`), as `R CMD check` compares them with the docs.
    if (!isFALSE(the$trace_formals)) {
      new_formals <- trace_formals(
        formals(x),
        parent_functions,
        attr(x, "srcref")
      )
      if (is.null(new_formals)) {
        new_formals <- list()
      }
      formals(x) <- new_formals
    }
    body(x) <- fun_body
    x
  } else if (is.pairlist(x)) {
    as.pairlist(recurse(x))
  } else if (is.expression(x)) {
    as.expression(recurse(x))
  } else if (is.list(x)) {
    recurse(x)
  } else {
    covr_inform("Unknown language class: {paste(class(x), collapse = '/')}")
    x
  }
}

rlang_templates <- c("expr", "exprs", "quo", "quos", "inject")

# The names of quote() and the template functions that `fun` binds itself.
# `quote` also counts as bound if its enclosing environments bind it before
# base, which isn't read: it can be active or an unforced promise, which runs
# user code.
bound_quotation_names <- function(fun) {
  # Only the names the function calls matter.
  names <- intersect(
    c("quote", "bquote", rlang_templates),
    all.names(call("function", formals(fun), body(fun)))
  )
  if (length(names) == 0L) {
    return(character())
  }
  bound <- union(
    intersect(names, names(formals(fun))),
    c(bound_names(formals(fun), names), bound_names(body(fun), names))
  )
  if (
    "quote" %in%
      names &&
      !"quote" %in% bound &&
      encloses_binding(environment(fun), "quote")
  ) {
    bound <- c(bound, "quote")
  }
  bound
}

encloses_binding <- function(env, name) {
  while (
    !identical(env, emptyenv()) &&
      !identical(env, baseenv()) &&
      !identical(env, .BaseNamespaceEnv)
  ) {
    if (exists(name, envir = env, inherits = FALSE)) {
      return(TRUE)
    }
    env <- parent.env(env)
  }
  FALSE
}

# Which of `names` `x` binds: as the target of an assignment or a `for` loop,
# the matched target of `assign()`, `delayedAssign()` or
# `makeActiveBinding()`, a name of the data of `with()` or `within()`, or a
# formal of a function it defines. Argument names and strings elsewhere don't
# bind them. One walk of `x` for all of `names`.
bound_names <- function(x, names) {
  bound <- character()
  target_name <- function(target) {
    if (is.symbol(target)) {
      target <- as.character(target)
    }
    if (is.character(target) && length(target) == 1L && target %in% names) {
      target
    }
  }
  walk <- function(x) {
    if (!is.call(x) && !is.pairlist(x) && !is.expression(x)) {
      return()
    }
    if (is.call(x)) {
      head <- base_call_name(x[[1L]]) %||% ""
      first <- if (length(x) >= 2L && !is_missing_arg(x[[2L]])) x[[2L]]
      if (head %in% c("<-", "=", "<<-", "for")) {
        bound <<- c(bound, target_name(first))
      } else if (head == "function") {
        bound <<- c(bound, intersect(names(first), names))
      } else if (head %in% names(binding_args)) {
        arg <- binding_args[[head]]
        fun <- if (head %in% c("with", "within")) {
          function(data, expr, ...) NULL
        } else {
          get(head, baseenv())
        }
        matched <- tryCatch(
          as.list(match.call(fun, x)),
          error = function(e) NULL
        )
        value <- matched[[arg]]
        bound <<- c(
          bound,
          if (arg == "data") {
            if (is.call(value)) intersect(names(value), names)
          } else {
            target_name(value)
          }
        )
      }
    }
    for (i in seq_along(x)) {
      if (!is_missing_arg(x[[i]])) {
        walk(x[[i]])
      }
    }
  }
  walk(x)
  unique(bound)
}

binding_args <- c(
  assign = "x",
  delayedAssign = "x",
  makeActiveBinding = "sym",
  with = "data",
  within = "data"
)

# `"bquote"` or `"rlang"` if `head` calls `bquote()` or one of rlang's
# templates, whose unquoted operands are evaluated, else `NULL`. An unqualified
# name must be found as that function from the function being traced, without
# reading active bindings or unforced promises.
template_kind <- function(head) {
  if (is.symbol(head)) {
    ns <- NULL
    name <- as.character(head)
  } else if (
    is.call(head) &&
      length(head) == 3L &&
      (identical(head[[1L]], as.symbol("::")) ||
        identical(head[[1L]], as.symbol(":::"))) &&
      is.symbol(head[[2L]]) &&
      is.symbol(head[[3L]])
  ) {
    ns <- as.character(head[[2L]])
    name <- as.character(head[[3L]])
  } else {
    return(NULL)
  }
  kind <- if (name == "bquote") {
    "bquote"
  } else if (name %in% rlang_templates) {
    "rlang"
  }
  if (is.null(kind)) {
    return(NULL)
  }
  pkg <- if (kind == "bquote") "base" else "rlang"
  if (!is.null(ns)) {
    # Also a re-export, e.g. `dplyr::expr`.
    return(if (ns == pkg || imports_from(ns, pkg, name)) kind)
  }
  if (name %in% the$trace_bound || !resolves_to(name, pkg)) {
    return(NULL)
  }
  kind
}

# Whether `name`, looked up from the function being traced, is a function of
# the package `pkg`.
resolves_to <- function(name, pkg) {
  env <- the$trace_env %||% globalenv()
  while (!identical(env, emptyenv())) {
    if (exists(name, envir = env, inherits = FALSE)) {
      # The lazy-load promises of base and of the package itself run no user
      # code.
      if (identical(env, baseenv()) || identical(env, .BaseNamespaceEnv)) {
        return(pkg == "base")
      }
      if (isNamespace(env) && getNamespaceName(env) == pkg) {
        return(TRUE)
      }
      # Imports and attached packages are known from their metadata.
      env_name <- attr(env, "name") %||% ""
      if (identical(env_name, paste0("package:", pkg))) {
        return(TRUE)
      }
      if (startsWith(env_name, "imports:")) {
        return(imports_from(sub("^imports:", "", env_name), pkg, name))
      }
      if (
        bindingIsActive(name, env) || isTRUE(is_unforced_promise(env, name))
      ) {
        return(FALSE)
      }
      fun <- get(name, envir = env, inherits = FALSE)
      return(
        is.function(fun) &&
          environmentName(topenv(environment(fun) %||% baseenv())) == pkg
      )
    }
    env <- parent.env(env)
  }
  FALSE
}

# Whether the loaded namespace `ns` imports `name` from `pkg`.
imports_from <- function(ns, pkg, name) {
  if (!ns %in% loadedNamespaces()) {
    return(FALSE)
  }
  imports <- getNamespaceImports(ns)
  any(vapply(
    imports[names(imports) == pkg],
    function(x) isTRUE(x) || name %in% x,
    logical(1)
  ))
}

# Whether `x` is an unquote of the template being traced: `.()` or `..()` of
# `bquote()`, or `!!` (also `!!!`) of rlang.
is_template_unquote <- function(x) {
  head <- x[[1L]]
  switch(
    the$trace_template %||% "",
    bquote = identical(head, as.symbol(".")) ||
      identical(head, as.symbol("..")),
    rlang = identical(head, as.symbol("!")) &&
      length(x) == 2L &&
      is.call(x[[2L]]) &&
      identical(x[[2L]][[1L]], as.symbol("!")),
    FALSE
  )
}

.counters <- new.env(parent = emptyenv())
.current_test <- new.env(parent = emptyenv())

# The expression for the native routine that the counters call: by default
# `covr:::covr_count`, or `the$count_routine`, which `instrument_base_r()` sets
# to an expression for a routine that the loader of base binds, as the
# instrumented code of base R can't call `:::`. It also sets `the$count_call` to
# an expression for `.Call`, as `R CMD check` of the base packages would report
# every counter that calls `.Call` with a routine it can't find.
count_routine <- function() {
  the$count_routine %||% covr_call("covr_count")
}

# A call counting `key` with `covr_count()`.
#
# The `.Call` symbol rather than the `.Call` primitive itself: code that walks
# the calls of a function and treats each function it finds as having a body
# and an environment, as callr does to remove the source references of a
# function it sends to another process, fails on a primitive. `base::.Call` is
# slower to look up in every count, so it is only used where a `.Call`
# function would mask the primitive (see `dot_call()`). Keys are strings, so
# traced functions can be saved, e.g. in the lazy-load database of an
# instrumented package. In a process where the key isn't registered, e.g. one
# that a traced function was sent to, the call runs but doesn't count.
count_call <- function(key) {
  as.call(list(
    the$count_call %||% the$dot_call %||% as.symbol(".Call"),
    count_routine(),
    key
  ))
}

# Make `covr_count()` count the evaluations of `key` (see src/count.c). A key
# keeps its count for the life of the process, also after `clear_counters()`,
# so instrumented functions always count into their own trace.
register_count <- function(key) {
  invisible(.Call(covr_counter_add, as.character(key)))
}

# Add the counts held in C to the values of the traces and reset them. Call
# before reading the values of `.counters`.
sync_counts <- function() {
  # Not those of base R, which saves its own (see `instrument_base_r()`)
  counts <- .Call(covr_counter_take, FALSE)
  keys <- names(counts)
  # The arms of decisions counted in C (see `arm_count()`)
  arm <- is_arm_key(keys)
  if (any(arm)) {
    add_arm_counts(counts[arm])
    counts <- counts[!arm]
    keys <- keys[!arm]
  }
  # By position, as looking up each count by name takes quadratic time
  for (i in seq_along(counts)) {
    key <- keys[[i]]
    if (!is.null(.counters[[key]]$value)) {
      .counters[[key]]$value <- .counters[[key]]$value + counts[[i]]
    }
  }
  invisible()
}


# Initialize a new counter
#
# @param src_ref a `srcref()`
# @param parent_functions the functions that this srcref is contained in.
new_counter <- function(src_ref, parent_functions) {
  key <- key(src_ref, scope = the$scope)
  # Keep the counts of a trace that already exists, e.g. when a function is
  # replaced in an environment that is traced again (#641).
  if (is.null(.counters[[key]]$value)) {
    .counters[[key]]$value <- 0
  }
  if (!isTRUE(getOption("covr.record_tests", FALSE))) {
    register_count(key)
  }
  .counters[[key]]$srcref <- counter_srcref(src_ref)
  .counters[[key]]$functions <- parent_functions
  if (
    isTRUE(getOption("covr.record_tests", FALSE)) &&
      is.null(.counters[[key]]$tests)
  ) {
    new_test_counter(key)
  }
  key
}

# Increment a given counter and record the test that hit it
#
# Used instead of `covr_count()` in code instrumented with
# `options(covr.record_tests = TRUE)`.
#
# @param key generated with `key()`
count_and_record <- function(key) {
  .counters[[key]]$value <- .counters[[key]]$value + 1L
  count_test(key)
}

# Whether the body of `fun` was already instrumented by `trace_calls()`.
is_traced <- function(fun) {
  if (!is.function(fun) || is.primitive(fun)) {
    return(FALSE)
  }
  x <- body(fun)
  # Instrumented bodies start with a counter, so check that before searching
  # the whole body.
  if (starts_with_count(x)) {
    return(TRUE)
  }
  # `all.names()` is fast, so only search functions that might be traced.
  nms <- all.names(x)
  any(c("count_and_record", "covr_count") %in% nms) &&
    "covr" %in% nms &&
    has_count_call(x)
}

is_if_else <- function(x) {
  length(x) == 4L && identical(x[[1L]], as.name("if"))
}

is_brace_call <- function(x) {
  is.call(x) && is_brace(x[[1L]])
}

# Whether `x` is `!!!y`, rlang's splice operator.
is_splice <- function(x) {
  for (i in 1:3) {
    if (!is.call(x) || length(x) != 2L || !identical(x[[1L]], as.name("!"))) {
      return(FALSE)
    }
    x <- x[[2L]]
  }
  TRUE
}

# Whether `x` is `if (TRUE) { <count call>; expr }`, as added by
# `trace_calls()`, or a `{` call that starts with it.
starts_with_count <- function(x) {
  if (!is.call(x)) {
    return(FALSE)
  }
  if (identical(x[[1L]], as.name("{")) && length(x) > 1L) {
    x <- x[[2L]]
  }
  is.call(x) &&
    length(x) == 3L &&
    identical(x[[1L]], as.name("if")) &&
    isTRUE(x[[2L]]) &&
    is.call(x[[3L]]) &&
    length(x[[3L]]) > 1L &&
    is.call(x[[3L]][[2L]]) &&
    is_covr_count_call(x[[3L]][[2L]])
}

# Stops at the first counter, which instrumented code has near its start.
has_count_call <- function(x) {
  if (is_covr_count_call(x)) {
    return(TRUE)
  }
  for (i in seq_along(x)) {
    if (is.call(x[[i]]) && has_count_call(x[[i]])) {
      return(TRUE)
    }
  }
  FALSE
}

# Clear the traces of one scope, or all traces of all scopes if `scope` is
# `NULL`. The traces of a package are cleared when it is traced again, which
# must not touch the traces of other packages loaded in the process (#786).
clear_counters <- function(scope = NULL) {
  if (!is.null(scope)) {
    # Counts in C that belong to other scopes are only added to their traces
    # by `sync_counts()`, and the reset of a full clear would lose them.
    sync_counts()
    keys <- ls(.counters, all.names = TRUE)
    rm(envir = .counters, list = keys[in_scope(keys, scope)])
    branches <- .counters[["branches"]]
    if (is.environment(branches)) {
      keys <- ls(branches, all.names = TRUE)
      rm(envir = branches, list = keys[in_scope(keys, scope)])
    }
    # Without other traces there is nothing to keep, so clear it all, as this
    # also drops the recorded tests.
    if (
      length(setdiff(ls(.counters, all.names = TRUE), c("tests", "branches")))
    ) {
      return(invisible())
    }
  }
  .Call(covr_counter_reset, FALSE)
  rm(envir = .counters, list = ls(envir = .counters, all.names = TRUE))
  rm(envir = .current_test, list = ls(envir = .current_test))
  invisible()
}

# Set the counts of the traces of one scope, or of all scopes, to zero,
# keeping the traces themselves. `keep_pending` keeps the corrections that
# `break`s have taken back from branches (see `zero_branches()`).
zero_counters <- function(scope = NULL, keep_pending = FALSE) {
  keys <- ls(.counters, all.names = TRUE)
  if (is.null(scope)) {
    .Call(covr_counter_reset, FALSE)
    keys <- setdiff(keys, c("tests", "branches"))
  } else {
    # Add the counts of other scopes to their traces before they are reset
    sync_counts()
    keys <- keys[in_scope(keys, scope)]
  }
  for (key in keys) {
    .counters[[key]]$value <- 0
  }
  zero_branches(scope, keep_pending)
}

# A key with a directory always starts with "<scope>/", even when the
# scope is empty, so the directory can't be mistaken for a package name.
in_scope <- function(keys, scope) {
  if (identical(scope, anonymous_scope)) {
    startsWith(keys, "/") |
      (!grepl("/", keys, fixed = TRUE) & !(keys %in% c("tests", "branches")))
  } else {
    startsWith(keys, paste0(scope, "/"))
  }
}

# The traces of `scope` as a list, with the recorded tests, which are shared
# by all scopes, and an environment with the branches of the scope.
scope_counters <- function(scope) {
  counters <- as.list(.counters, all.names = TRUE)
  keys <- names(counters) %||% character()
  res <- counters[in_scope(keys, scope)]
  if (!is.null(counters[["tests"]])) {
    res[["tests"]] <- counters[["tests"]]
  }
  branches <- counters[["branches"]]
  if (is.environment(branches)) {
    keys <- ls(branches, all.names = TRUE)
    keys <- keys[in_scope(keys, scope)]
    if (length(keys)) {
      res[["branches"]] <- list2env(
        mget(keys, envir = branches),
        parent = emptyenv()
      )
    }
  }
  res
}

# The file path and position of a trace or decision. Keep installed sources
# relative to their package so traces from different checkouts merge, but
# not e.g. re-exported functions with a source file of the same name. Files
# that were read from disk are named by their absolute path, relative to the
# directory they were sourced from (`srcfile$wd`), so aliases of a file, e.g.
# `x.R`, `./x.R` and its absolute path, share their traces, and files of the
# same name sourced from different directories don't. Sources that were not
# read from a file, e.g. `parse(text = )`, keep their name, unless
# `normalize` is `TRUE`.
key <- function(x, scope = NULL, normalize = FALSE) {
  srcfile <- attr(x, "srcfile")
  file <- get_source_filename(x, full.names = TRUE)
  if (!is.null(scope) && nzchar(scope) && is_package_source(srcfile, scope)) {
    file <- sub("^.*/R/", "R/", file)
  } else if (is_string(file) && (normalize || isTRUE(srcfile$isFile))) {
    file <- source_path(file, srcfile$wd)
  }
  if (!is.null(scope)) {
    if (nzchar(scope) || grepl("/", file, fixed = TRUE)) {
      file <- paste0(scope, "/", file)
    }
  }
  paste(collapse = ":", c(file, x))
}

# Trace the default values of the arguments of a function whose srcref is
# `fun_ref`, with srcrefs for conditionals in them, so their branches get
# their own counters as in the body (see `impute_formal_srcrefs()`). The
# parse data is only looked up if a conditional needs it.
trace_formals <- function(x, parent_functions, fun_ref) {
  if (is.null(x) || is.null(fun_ref)) {
    return(trace_calls(x, parent_functions))
  }
  refs <- NULL
  formal_ref <- function(i) {
    force(i)
    function() {
      if (is.null(refs)) {
        refs <<- impute_formal_srcrefs(fun_ref) %||% list()
      }
      if (i <= length(refs)) refs[[i]]
    }
  }
  res <- lapply(seq_along(x), function(i) {
    trace_calls(x[[i]], parent_functions, impute_ref = formal_ref(i))
  })
  names(res) <- names(x)
  as.pairlist(res)
}
