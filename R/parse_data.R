impute_srcref <- function(x, parent_ref) {
  if (!is_conditional_or_loop(x)) {
    return(NULL)
  }
  children <- parse_children(parent_ref)
  if (is.null(children)) {
    return(NULL)
  }
  pd_child <- children$pd_child
  pd <- children$pd
  make_srcref <- children$make_srcref
  res <- impute_conditional(x, pd, pd_child, make_srcref)
  if (!is.null(res) && !identical(children$ref, parent_ref)) {
    attr(res, "decision_srcref") <- children$ref
  }
  res
}

# Srcrefs for the components of a call without its own srcrefs, used only to
# find conditionals nested in it (e.g. `x <- if (a) b else c`), so the
# expressions in their branches get their own counters (#279).
impute_child_srcrefs <- function(x, parent_ref) {
  children <- parse_children(parent_ref)
  if (is.null(children)) {
    return(NULL)
  }
  pd_child <- children$pd_child
  make_srcref <- children$make_srcref
  token <- pd_child$token
  n <- length(token)
  is_expr <- token == "expr"

  res <- if (token[[1]] == "FUNCTION" || token[[1]] == "'\\\\'") {
    # function definition: only the body (the last expression) is imputed
    list(NULL, NULL, make_srcref(max(which(is_expr))), NULL)[seq_along(x)]
  } else if (n == 3 && is_expr[[1]] && is_expr[[3]] && !is_expr[[2]]) {
    if (token[[2]] == "RIGHT_ASSIGN") {
      list(NULL, make_srcref(3), make_srcref(1))
    } else {
      list(NULL, make_srcref(1), make_srcref(3))
    }
  } else if (n == 2 && is_expr[[2]]) {
    list(NULL, make_srcref(2))
  } else if (n == 3 && token[[1]] == "'('" && is_expr[[2]]) {
    list(NULL, make_srcref(2))
  } else if (n == 3 && is_expr[[1]] && token[[2]] %in% c("'$'", "'@'")) {
    # `x$name` or `x@name`: the name is a symbol or a string
    list(NULL, make_srcref(1), NULL)
  } else if (n >= 3 && is_expr[[1]] && token[[2]] %in% c("'('", "'['", "LBB")) {
    # function call or subset: one argument per separator. The function of a
    # call is its first element, which gets no srcref, but the object of
    # `x[i]` is the first argument of `[`.
    args <- list()
    current <- NULL
    for (i in seq(3, n)) {
      if (token[[i]] %in% c("','", "')'", "']'")) {
        args[length(args) + 1L] <- list(current)
        current <- NULL
        if (token[[i]] != "','") break
      } else if (is_expr[[i]]) {
        current <- make_srcref(i)
      }
    }
    # `f()` has no arguments but still produces one empty slot
    if (identical(token[[3]], "')'")) {
      args <- list()
    }
    c(list(NULL), if (token[[2]] != "'('") list(make_srcref(1)), args)
  } else {
    NULL
  }

  if (length(res) != length(x)) {
    return(NULL)
  }
  res
}

# The srcref of the body of a function, given the srcref of the function.
impute_body_srcref <- function(fun_ref) {
  children <- parse_children(fun_ref)
  if (is.null(children)) {
    return(NULL)
  }
  is_expr <- children$pd_child$token == "expr"
  children$make_srcref(max(which(is_expr)))
}

# The srcrefs of the default values of the arguments of a function, given the
# srcref of the function: one element for each argument, `NULL` for an
# argument without a default.
impute_formal_srcrefs <- function(fun_ref) {
  children <- parse_children(fun_ref)
  if (is.null(children)) {
    return(NULL)
  }
  token <- children$pd_child$token
  n <- length(token)
  lapply(which(token == "SYMBOL_FORMALS"), function(i) {
    if (
      i + 2L <= n &&
        token[[i + 1L]] == "EQ_FORMALS" &&
        token[[i + 2L]] == "expr"
    ) {
      children$make_srcref(i + 2L)
    }
  })
}

# Locate `parent_ref` in the parse data and return its child tokens, along with
# a function to create srcrefs for them.
parse_children <- function(parent_ref) {
  if (is.null(parent_ref)) {
    return(NULL)
  }

  pd <- get_tokens(parent_ref)
  if (is.null(pd)) {
    return(NULL)
  }
  pd_expr <-
    ((pd$line1 == parent_ref[[1L]] & pd$line2 == parent_ref[[3L]]) |
      (pd$line1 == parent_ref[[7L]] & pd$line2 == parent_ref[[8L]])) &
    pd$col1 == parent_ref[[2L]] &
    pd$col2 == parent_ref[[4L]] &
    pd$token %in% c("expr", "forcond")
  pd_expr_idx <- which(pd_expr)
  if (length(pd_expr_idx) == 0L) {
    return(NULL)
  } # srcref not found in parse data

  # Use the first expr if more than one spans the srcref
  pd_expr_idx <- pd_expr_idx[[1L]]

  expr_id <- pd$id[pd_expr_idx]
  inner_idx <- NULL
  if (pd$token[pd_expr_idx] == "forcond") {
    # `impute_conditional()` assigns the `forcond` token `(var in seq)` to a
    # `for` loop's sequence; unwrap it to the inner `expr` so conditionals and
    # loops inside the sequence can impute their own srcrefs.
    inner <- which(pd$parent == expr_id & pd$token == "expr")
    if (length(inner) == 0L) {
      return(NULL)
    }
    inner_idx <- inner[[1L]]
    expr_id <- pd$id[inner_idx]
  }
  # Subset the data frame once, excluding comments, as `[.data.frame` is slow
  rows <- which(pd$parent == expr_id & pd$token != "COMMENT")
  rows <- rows[order(pd$line1[rows], pd$col1[rows])]
  pd_child <- pd[rows, ]

  # For `lhs |> rhs` the srcref covers the whole pipe expression, but the call
  # is `rhs` with `lhs` in it. Use the parse data of `rhs`, with `lhs` in place
  # of a `_` placeholder (R 4.2+ `call(arg = _)`, R 4.3+ `_$a`, `_[i]`,
  # `_[[i]]` and `_@a`), or else inserted as the first argument of the call, so
  # it matches the parse data of the call. The parser allows a placeholder
  # nowhere else but at the head of a longer extraction chain, e.g. `_$a$b`,
  # where `lhs` belongs in a nested call, so no srcrefs are imputed for it.
  if (any(pd_child$token == "PIPE")) {
    lhs <- pd_child[1L, ]
    rhs_id <- pd_child$id[[nrow(pd_child)]]
    pd_child <- pd[pd$parent == rhs_id, ]
    pd_child <- pd_child[order(pd_child$line1, pd_child$col1), ]
    pd_child <- pd_child[pd_child$token != "COMMENT", ]
    placeholder <- which(pd_child$id %in% pd$parent[pd$token == "PLACEHOLDER"])
    if (length(placeholder) == 1L) {
      pd_child[placeholder, ] <- lhs
    } else {
      open <- which(pd_child$token == "'('")
      if (length(open) == 0L) {
        return(NULL)
      }
      open <- open[[1L]]
      comma <- lhs
      comma$token <- "','"
      pd_child <- rbind(
        pd_child[seq_len(open), ],
        lhs,
        if (pd_child$token[[open + 1L]] != "')'") comma,
        pd_child[-seq_len(open), ]
      )
    }
  }

  # `pd` has either the lines of the file (from `get_parse_data()`) or the
  # lines of the parsed, collated source (from `getParseData(srcref)`). The
  # srcrefs created here always use the lines of the file for the first and
  # last line and the lines of the parsed source for the parsed lines, like
  # the srcrefs of the parser, so a call gets the same key whichever way its
  # parse data is found.
  shift <- parent_ref[[7L]] - parent_ref[[1L]]
  pd_is_parsed <- pd$line1[pd_expr_idx] == parent_ref[[7L]] &
    pd$line2[pd_expr_idx] == parent_ref[[8L]]
  line_offset <- if (pd_is_parsed) shift else 0
  parsed_offset <- if (pd_is_parsed) 0 else shift

  make_srcref <- function(from, to = from) {
    if (length(from) == 0) {
      return(NULL)
    }

    srcref(
      attr(parent_ref, "srcfile"),
      c(
        pd_child$line1[from] - line_offset,
        pd_child$col1[from],
        pd_child$line2[to] - line_offset,
        pd_child$col2[to],
        pd_child$col1[from],
        pd_child$col2[to],
        pd_child$line1[from] + parsed_offset,
        pd_child$line2[to] + parsed_offset
      )
    )
  }

  ref <- if (is.null(inner_idx)) {
    parent_ref
  } else {
    srcref(
      attr(parent_ref, "srcfile"),
      c(
        pd$line1[inner_idx] - line_offset,
        pd$col1[inner_idx],
        pd$line2[inner_idx] - line_offset,
        pd$col2[inner_idx],
        pd$col1[inner_idx],
        pd$col2[inner_idx],
        pd$line1[inner_idx] + parsed_offset,
        pd$line2[inner_idx] + parsed_offset
      )
    )
  }

  list(pd = pd, pd_child = pd_child, make_srcref = make_srcref, ref = ref)
}

impute_conditional <- function(x, pd, pd_child, make_srcref) {
  switch(
    as.character(x[[1L]]),
    "if" = {
      src_ref <- list(
        NULL,
        make_srcref(3),
        make_srcref(5),
        make_srcref(7)
      )
      # the fourth component isn't used for an "if" without "else"
      src_ref[seq_along(x)]
    },

    "for" = {
      list(
        NULL,
        NULL,
        make_srcref(2),
        make_srcref(3)
      )
    },

    "while" = {
      list(
        NULL,
        make_srcref(3),
        make_srcref(5)
      )
    },

    "switch" = {
      exprs <- tail(which(pd_child$token == "expr"), n = -1)

      # Add NULLs for drop through conditions
      token <- pd_child$token
      next_token <- c(tail(token, n = -1), NA_character_)
      drops <- which(token == "EQ_SUB" & next_token != "expr")

      exprs <- sort(c(exprs, drops))

      ignore_drop_through <- function(x) {
        if (x %in% drops) {
          return(NULL)
        }
        x
      }

      exprs <- lapply(exprs, ignore_drop_through)

      # Don't create srcrefs for ... conditions
      ignore_dots <- function(x) {
        if (identical("...", pd$text[pd$parent == pd_child$id[x]])) {
          return(NULL)
        }
        x
      }

      exprs <- lapply(exprs, ignore_dots)

      src_ref <- c(list(NULL), lapply(exprs, make_srcref))

      # A trailing comma (e.g. `switch(x, a = 1, )`) adds an empty argument
      # with no expression in the parse data
      length(src_ref) <- length(x)
      src_ref
    }
  )
}

is_conditional_or_loop <- function(x) {
  is.symbol(x[[1L]]) &&
    as.character(x[[1L]]) %in% c("if", "for", "while", "switch")
}

# The parse data of each file of the concatenated source of an installed
# package, which has a `#line` directive at the start of each file, keyed by
# file name. Each entry also has the srcfile it is from, as `source`, so a file
# of another srcfile with the same name, e.g. one that was edited and sourced
# again, is parsed again. The files of a srcfile are parsed the first time one
# of them is asked for, so the srcfiles of other packages, e.g. of the `clone()`
# method R6 adds to a class, don't stop the files of the package from being
# cached (#768).
package_parse_data <- new.env()

get_parse_data <- function(srcfile) {
  filename <- srcfile[["filename"]]
  if (!nzchar(filename)) {
    return(NULL)
  }
  source <- srcfile[["original"]] %||% srcfile
  cached <- package_parse_data[[filename]]
  if (!identical(cached$source, source)) {
    cache_parse_data(source)
    cached <- package_parse_data[[filename]]
    if (!identical(cached$source, source)) {
      # No parse data, so `get_tokens()` uses `getParseData()`
      cached <- list(source = source, data = NULL)
      assign(filename, cached, envir = package_parse_data)
    }
  }
  cached$data
}

cache_parse_data <- function(source) {
  lines <- getSrcLines(source, 1L, Inf)
  matches <- match_line_directives(lines)
  lines_split <- split_on_line_directives(lines, matches)
  # A file can only be parsed on its own if it starts at line 1 and isn't split
  # in several parts, as in the source of an installed package
  files <- names(lines_split)
  starts_at_1 <- na.omit(matches$line_number) == "1"
  whole <- starts_at_1 & !files %in% files[duplicated(files)]
  for (i in which(whole)) {
    data <- withr::with_options(c(keep.parse.data = TRUE), {
      getParseData(
        parse(text = lines_split[[i]], keep.source = TRUE),
        includeText = NA
      )
    })
    assign(
      files[[i]],
      list(source = source, data = data),
      envir = package_parse_data
    )
  }
}

clean_parse_data <- function() {
  rm(list = ls(package_parse_data), envir = package_parse_data)
}

get_tokens <- function(srcref) {
  # Before R 4.4.0, covr's custom get_parse_data is necessary because
  # utils::getParseData returns parse data for only the last file in the
  # package. That issue (bug#16756) is fixed in R 4.4.0 (r84538).
  #
  # On R 4.4.0, continue to use get_parse_data because covr's code expects the
  # result to be limited to the srcref file. getParseData will return parse data
  # for all of the package's files.
  get_parse_data(attr(getSrcref(srcref), "srcfile")) %||%
    # This covers the non-installed file case where the source file isn't a
    # concatenated file with "line N" directives.
    getParseData(srcref)
}
