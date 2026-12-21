# Parses the JSON intermediate format written by `gcov --json-format`
# (gcc >= 9). Each file describes one object file, and lists the lines of
# every source file and header compiled into it.
parse_gcov_json <- function(file, package_path = "") {
  if (!file.exists(file)) {
    return(NULL)
  }

  # fromJSON() opens and closes the connection
  json <- jsonlite::fromJSON(gzfile(file), simplifyVector = FALSE)

  # Source file names are relative to the directory the code was compiled in
  cwd <- json$current_working_directory %||% "."

  res <- lapply(json$files, function(x) {
    source_file <- x$file
    if (!is_absolute_path(source_file)) {
      source_file <- file.path(cwd, source_file)
    }
    source_file <- normalize_path(source_file)

    if (!length(x$lines) || !in_package_path(source_file, package_path)) {
      return(NULL)
    }

    line <- viapply(x$lines, function(l) as.integer(l$line_number))
    count <- vdapply(x$lines, function(l) as.numeric(l$count))
    unexecuted <- vlapply(x$lines, function(l) isTRUE(l$unexecuted_block))

    # Functions gcov groups together, such as the instantiations of a
    # template, list their lines separately, so add them up like the text
    # output does.
    values <- tapply(count, line, sum)
    partial <- tapply(unexecuted, line, any) & values > 0

    # gcov's `unexecuted_block` marks lines with blocks that never ran, e.g.
    # `if (x) f();` when `f()` never runs (#604).
    if (gcov_partial_as_uncovered()) {
      values[partial] <- 0
    }

    lines <- as.integer(names(values))
    values <- as.numeric(values)

    # There are no functions for gcov, so we set everything to NA
    functions <- rep(NA_character_, length(values))

    line_coverages(source_file, list(line = lines), values, functions)
  })

  unlist(res, recursive = FALSE)
}

# Is the source file in the package, or one of the
# `covr.gcov_additional_paths`? An empty path doesn't restrict the files, which
# is used to parse a report on its own.
in_package_path <- function(source_file, package_path) {
  if (!file.exists(source_file)) {
    return(FALSE)
  }
  if (any(!nzchar(package_path))) {
    return(TRUE)
  }
  any(path_in_roots(source_file, package_path))
}

# Partially executed lines count as covered by default, or as uncovered with
# `options(covr.gcov_partial = "uncovered")`.
gcov_partial_as_uncovered <- function() {
  partial_as <- match.arg(
    getOption("covr.gcov_partial", "covered"),
    c("covered", "uncovered")
  )
  partial_as == "uncovered"
}

# Parses the text output of `gcov -a`, for gcov implementations without
# `--json-format` (llvm-cov and gcc < 9).
# this does not handle LCOV_EXCL_START ect.
parse_gcov <- function(file, package_path = "", unexecuted_block = "%%%%%") {
  if (!file.exists(file)) {
    return(NULL)
  }

  lines <- readLines(file)
  source_file <- rex::re_matches(
    lines[1],
    rex::rex("Source:", capture(name = "source", anything))
  )$source

  # retrieve full path to the source files
  source_file <- normalize_path(source_file)

  # If the source file does not start with the package path or does not exist ignore it.
  if (!in_package_path(source_file, package_path)) {
    return(NULL)
  }

  # gcc >= 8 follows the lines of functions it groups together, such as the
  # instantiations of a template, with the lines of each function again,
  # between `------------------` separators. Only keep the combined lines, so
  # they are not counted twice. These are already marked with `*` if partially
  # executed.
  lines <- lines[!in_gcov_function_section(lines)]

  # With `gcov -a` each line is followed by the counts of its basic blocks,
  # e.g. `$$$$$:    4-block  1` for a block that never ran.
  blocks <- rex::re_matches(
    lines,
    rex::rex(
      start,
      any_spaces,
      capture(name = "coverage", except_some_of(space, ":")),
      ":",
      any_spaces,
      capture(name = "line", digits),
      "-block"
    )
  )
  unexecuted_lines <- blocks$line[
    !is.na(blocks$coverage) & blocks$coverage == unexecuted_block
  ]

  re <- rex::rex(
    any_spaces,
    capture(name = "coverage", some_of(digit, "-", "#", "=", "*")),
    ":",
    any_spaces,
    capture(name = "line", digits),
    ":"
  )

  matches <- rex::re_matches(lines, re)

  # Exclude lines with no match to the pattern
  lines <- lines[!is.na(matches$coverage)]
  matches <- na.omit(matches)

  # gcov lines which have no coverage; `=====` marks lines only reached by
  # exceptions, e.g. a `catch` block that never ran
  matches$coverage[matches$coverage %in% c("#####", "=====")] <- 0 # nolint

  # A line is only partially executed if some of its blocks never ran (e.g.
  # `if (x) f();` when `f()` never runs). gcc >= 8 marks these lines with a
  # trailing `*` (e.g. `3*`), but llvm-cov and older gcc do not, so we also
  # look for unexecuted blocks in the `gcov -a` output (#610).
  starred <- endsWith(matches$coverage, "*")
  matches$coverage[starred] <- sub(
    "*",
    "",
    matches$coverage[starred],
    fixed = TRUE
  )
  partial <- starred |
    (matches$line %in% unexecuted_lines & matches$coverage != "-")
  if (gcov_partial_as_uncovered()) {
    matches$coverage[partial] <- "0"
  }

  coverage_lines <- matches$line != "0" & matches$coverage != "-"
  matches <- matches[coverage_lines, ]

  values <- as.numeric(matches$coverage)

  if (any(is.na(values))) {
    bad <- unique(matches$coverage[is.na(values)])
    covr_abort(c(
      "Can't parse gcov line counts.",
      x = "Unexpected count{?s}: {.val {bad}}."
    ))
  }

  # There are no functions for gcov, so we set everything to NA
  functions <- rep(NA_character_, length(values))

  line_coverages(source_file, matches, values, functions)
}

# Is each line of gcov's text output in one of the sections listing the lines
# of a single function of a group? A separator followed by the function's name
# starts a section, and the separator after the last section is followed by a
# source line.
in_gcov_function_section <- function(lines) {
  separators <- which(lines == "------------------")
  if (!length(separators)) {
    return(rep(FALSE, length(lines)))
  }
  opens <- !grepl("^ *[^ ]+: *[0-9]+[:-]", lines[separators + 1])
  section <- findInterval(seq_along(lines), separators)
  section > 0 & opens[pmax(section, 1)]
}

# for mocking
readLines <- NULL
file.exists <- NULL

clean_gcov <- function(path) {
  src_dir <- file.path(path, "src")

  gcov_files <- list.files(
    src_dir,
    pattern = rex::rex(or(".gcda", ".gcno", ".gcov", ".gcov.json.gz"), end),
    full.names = TRUE,
    recursive = TRUE
  )

  unlink(gcov_files, expand = FALSE)
}

# The marker `gcov -a` uses for a basic block that never ran on a normal
# (non-exception) path. gcc >= 8 uses `%%%%%`, and `$$$$$` for blocks only
# reached by exceptions; older gcc swaps the two. llvm-cov (the gcov on macOS)
# uses `$$$$$` for every unexecuted block.
gcov_unexecuted_block <- function(gcov_path, gcov_args = NULL) {
  version <- tryCatch(
    system_output(gcov_path, c(gcov_args, "--version"), quiet = TRUE),
    error = function(e) character()
  )
  version <- c(version, "")[[1]]
  if (grepl("LLVM", version, fixed = TRUE)) {
    return("$$$$$")
  }
  major <- rex::re_matches(
    version,
    rex::rex(
      space,
      capture(name = "major", digits),
      ".",
      digits,
      any_non_spaces,
      end
    )
  )$major
  if (!is.na(major) && as.integer(major) < 8) "$$$$$" else "%%%%%"
}

# gcc >= 9 can write structured JSON instead of the text output, which
# llvm-cov (the gcov on macOS) and older gcc can't (#609).
gcov_json_supported <- function(gcov_path, gcov_args = NULL) {
  help <- tryCatch(
    system_output(gcov_path, c(gcov_args, "--help"), quiet = TRUE),
    error = function(e) character()
  )
  any(grepl("--json-format", help, fixed = TRUE))
}

find_gcov <- function() {
  path <- unname(Sys.which("gcov"))
  if (!nzchar(path)) {
    return(NA_character_)
  }
  path
}

# The gcov to use: `options(covr.gcov = )` if it is set, including to `""` to
# turn coverage of compiled code off or to `NA` for no gcov. Otherwise the gcov
# found with the build tools on the `PATH`, as Rtools' gcov isn't on it by
# default on Windows. This is looked up when it is needed rather than when covr
# is loaded, for that reason.
resolve_gcov <- function() {
  path <- getOption("covr.gcov")
  if (is.null(path)) {
    path <- with_build_tools(find_gcov())
  }
  path
}

# Run gcov, capturing its output so that failures report gcov's diagnostics.
# gcov exits with status 0 for objects with no functions; a nonzero status
# always means a real problem, e.g. a .gcno version mismatch (status 3) when
# the package was compiled with a different gcc than the gcov used (#537).
gcov_run <- function(gcov_path, args, quiet = TRUE) {
  if (!quiet) {
    covr_inform(output = wrap_command(command_line(gcov_path, args)))
  }
  res <- run_command(gcov_path, args)
  status <- res$status
  output <- c(res$stdout, res$stderr)
  if (!quiet && length(output)) {
    covr_inform(output = output)
  }
  if (status != 0L) {
    covr_abort(
      c(
        "Can't run gcov.",
        x = "Exit status {status}.",
        i = if (length(output)) "gcov output:"
      ),
      status = status,
      gcov_output = output,
      output = output,
      class = "covr_gcov_error"
    )
  }
  invisible(output)
}

# The reports in the current directory that match `pattern`, as a vector of
# their sizes and modification times named by their paths.
gcov_reports <- function(pattern) {
  files <- list.files(
    ".",
    pattern = pattern,
    recursive = TRUE,
    full.names = TRUE
  )
  info <- file.info(files)
  stats::setNames(paste(info$size, as.numeric(info$mtime)), files)
}

# The reports in `after` that are new or were rewritten since `before`, which
# are the ones the gcov that ran in between wrote. Other reports in the
# directory, such as those of an earlier run, aren't owned by it.
new_gcov_reports <- function(before, after) {
  files <- as.character(names(after))
  files[is.na(before[files]) | before[files] != after]
}

run_gcov <- function(
  path,
  quiet = TRUE,
  clean = TRUE,
  gcov_path = resolve_gcov(),
  gcov_args = getOption("covr.gcov_args", NULL)
) {
  src_path <- normalize_path(file.path(path, "src"))
  if (!file.exists(src_path)) {
    return()
  }

  withr::local_dir(src_path)

  gcov_inputs <- list.files(
    ".",
    pattern = rex::rex(".gcno", end),
    recursive = TRUE,
    full.names = TRUE
  )

  if (is.na(gcov_path)) {
    if (length(gcov_inputs)) {
      covr_abort(c(
        "Can't find gcov.",
        i = "Set its path with {.code options(covr.gcov = )}."
      ))
    }
    return()
  }

  # `options(covr.gcov = "")` turns off coverage of compiled code
  if (!nzchar(gcov_path)) {
    return()
  }

  text_format <- function() {
    unexecuted_block <- gcov_unexecuted_block(gcov_path, gcov_args)
    list(
      fallible = FALSE,
      args = "-a",
      pattern = rex::rex(".gcov", end),
      parse = function(file, package_path) {
        parse_gcov(file, package_path, unexecuted_block = unexecuted_block)
      }
    )
  }
  json_format <- list(
    fallible = TRUE,
    args = "--json-format",
    pattern = rex::rex(".gcov.json.gz", end),
    parse = parse_gcov_json
  )
  format <- if (gcov_json_supported(gcov_path, gcov_args)) {
    json_format
  } else {
    text_format()
  }

  run_gcov_format <- function(src, format) {
    before <- gcov_reports(format$pattern)
    failure <- tryCatch(
      gcov_run(
        gcov_path,
        args = c(gcov_args, src, format$args, "-p", "-o", dirname(src)),
        quiet = quiet
      ),
      covr_gcov_error = function(e) e
    )
    gcov_outputs <- new_gcov_reports(before, gcov_reports(format$pattern))
    # gcov can write reports before it fails, e.g. on a `.gcda` file that
    # doesn't match its `.gcno` file, which aren't to be trusted.
    if (inherits(failure, "covr_gcov_error")) {
      unlink(gcov_outputs, expand = FALSE)
      stop(failure)
    }

    if (!quiet) {
      covr_inform("gcov output for {.file {src}}:", output = gcov_outputs)
    }

    if (clean) {
      on.exit(unlink(gcov_outputs, expand = FALSE))
    } else {
      gcov_output_base <- file.path("..", "covr", src)
      gcov_output_targets <- sub(".", gcov_output_base, gcov_outputs)

      if (!quiet) {
        covr_inform(
          "gcov output targets for {.file {src}}:",
          output = gcov_output_targets
        )
      }

      lapply(
        unique(dirname(gcov_output_targets)),
        function(.x) dir.create(.x, recursive = TRUE, showWarnings = FALSE)
      )

      on.exit({
        if (!quiet) {
          covr_inform("Moving gcov outputs to the covr directory.")
        }
        file.rename(gcov_outputs, gcov_output_targets)
      })
    }

    parse <- function(file) {
      format$parse(
        file,
        package_path = c(path, getOption("covr.gcov_additional_paths", NULL))
      )
    }
    coverage <- tryCatch(
      unlist(lapply(gcov_outputs, parse), recursive = FALSE),
      error = function(e) if (format$fallible) e else stop(e)
    )
    list(outputs = gcov_outputs, coverage = coverage)
  }

  # An object gcov can't read, e.g. one whose `.gcno` file was overwritten by
  # a second build of its source (#810), is left out and its error recorded
  # here, named with the package directory, e.g. `pkgA/src/lib/a.gcno`, as
  # `package_coverage()` can measure several packages with objects of the same
  # name.
  failures <- list()

  run_gcov_one <- function(src) {
    tryCatch(
      {
        res <- run_gcov_format(src, format)
        # The JSON output of gcov versions we haven't seen might be named or
        # structured differently, so if gcov wrote no JSON for this file, or
        # it can't be parsed, use the text output instead. Errors from gcov
        # itself are still reported.
        if (
          format$fallible &&
            (!length(res$outputs) || inherits(res$coverage, "error"))
        ) {
          if (!quiet) {
            covr_inform("Falling back to gcov's text output for {.file {src}}.")
          }
          res <- run_gcov_format(src, text_format())
        }
        res$coverage
      },
      covr_gcov_error = function(e) {
        object <- file.path(
          basename(dirname(src_path)),
          "src",
          sub("^[.]/", "", src)
        )
        failures[[object]] <<- e
        NULL
      }
    )
  }

  res <- lapply(gcov_inputs, run_gcov_one)
  # The objects gcov can't read are left out with a warning rather than losing
  # the coverage of the whole package. If gcov can read none of them, e.g. as
  # they're from another compiler (#537), that's an error.
  if (length(failures)) {
    if (length(failures) == length(gcov_inputs)) {
      stop(failures[[1]])
    }
    warn_gcov_failures(failures)
  }
  res <- compact(unlist(res, recursive = FALSE))

  if (!length(res) && length(gcov_inputs)) {
    covr_warn("Can't find any coverage in the gcov output.")
  }

  res
}

# Warns that the objects whose `.gcno` files are the names of `failures` were
# left out, as gcov failed on them with the errors in `failures`.
warn_gcov_failures <- function(failures) {
  files <- names(failures)
  status <- vapply(failures, `[[`, numeric(1), "status")
  output <- unlist(lapply(failures, `[[`, "gcov_output"), use.names = FALSE)
  objects <- paste0(
    "{.file {files[[",
    seq_along(files),
    "]]}}: exit status {status[[",
    seq_along(files),
    "]]}."
  )
  names(objects) <- rep("x", length(objects))
  covr_warn(
    c(
      "Can't run gcov on {length(files)} object{?s}, leaving {?it/them} out.",
      objects,
      i = if (length(output)) "gcov output:"
    ),
    output = output
  )
}

line_coverages <- function(source_file, matches, values, functions) {
  # create srcfile reference from the source file, which may not end with a
  # newline
  src_file <- srcfilecopy(source_file, readLines(source_file, warn = FALSE))

  line_lengths <- vapply(
    src_file$lines[as.numeric(matches$line)],
    nchar,
    numeric(1)
  )

  res <- Map(
    function(line, length, value, func) {
      src_ref <- srcref(src_file, c(line, 1, line, length))
      res <- list(srcref = src_ref, value = value, functions = func)
      class(res) <- "line_coverage"
      res
    },
    matches$line,
    line_lengths,
    values,
    functions
  )

  if (!length(res)) {
    return(NULL)
  }

  names(res) <- vcapply(res, function(x) key(x$srcref, scope = anonymous_scope))

  class(res) <- "line_coverages"
  res
}
