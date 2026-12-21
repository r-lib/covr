`%||%` <- function(x, y) {
  if (!is.null(x)) {
    x
  } else {
    y
  }
}

compact <- function(x) {
  x[viapply(x, length) != 0]
}


local_branch <- function(dir = ".") {
  withr::with_dir(
    dir,
    branch <- system_output("git", c("rev-parse", "--abbrev-ref", "HEAD"))
  )
  trimws(branch)
}

current_commit <- function(dir = ".") {
  withr::with_dir(dir, commit <- system_output("git", c("rev-parse", "HEAD")))
  trimws(commit)
}

#' @export
`[.coverage` <- function(x, i, ...) {
  attrs <- attributes(x)
  attrs$names <- attrs$names[i]
  res <- unclass(x)
  res <- res[i]
  if (!is.null(attrs$branches)) {
    attrs$branches <- subset_branches(attrs$branches, res)
  }
  attributes(res) <- attrs
  res
}

to_title <- function(x) {
  rex::re_substitutes(
    x,
    rex::rex(rex::regex("\\b"), capture(any)),
    "\\U\\1",
    global = TRUE
  )
}

# The `line_number` and `filename` of the `#line` directives in `lines`, `NA`
# for other lines.
match_line_directives <- function(lines) {
  rex::re_matches(
    lines,
    rex::rex(
      start,
      any_spaces,
      "#line",
      spaces,
      capture(name = "line_number", digits),
      spaces,
      quotes,
      capture(name = "filename", anything),
      quotes
    )
  )
}

# Split lines into a list based on the line directives in the file.
split_on_line_directives <- function(
  lines,
  matches = match_line_directives(lines)
) {
  directive_lines <- which(!is.na(matches$line_number))
  if (!length(directive_lines)) {
    return(NULL)
  }

  # Shiny's `sourceUTF8()` wraps the lines of an app's file as
  # `c("..stacktraceon..({", '#line 1 "<file>"', <lines>, "})")`, so the
  # closing line isn't part of the file (#761)
  n <- length(lines)
  if (n > 1 && lines[[1]] == "..stacktraceon..({" && lines[[n]] == "})") {
    n <- n - 1
  }
  file_starts <- directive_lines + 1
  file_ends <- c(directive_lines[-1] - 1, n)
  # An empty file has no lines between its directive and the next one (or the
  # end), so `file_ends` is one less than `file_starts` (#522)
  res <- mapply(
    function(start, end) lines[seq.int(start, length.out = end - start + 1)],
    file_starts,
    file_ends,
    SIMPLIFY = FALSE
  )
  names(res) <- na.omit(matches$filename)
  res
}

traced_files <- function(x) {
  res <- list()
  filenames <- display_name(x)
  # The (concatenated) source is shared by many files, so read and split it
  # once per original srcfile rather than once per file.
  originals <- new.env(parent = emptyenv())
  for (i in which(filenames != "" & !duplicated(filenames))) {
    src_file <- attr(x[[i]]$srcref, "srcfile")
    filename <- filenames[[i]]

    id <- address(src_file$original %||% src_file)
    source <- originals[[id]]
    if (is.null(source)) {
      lines <- getSrcLines(src_file, 1, Inf)
      matches <- match_line_directives(lines)
      source <- list(
        lines = lines,
        split = split_on_line_directives(lines, matches),
        line_numbers = as.integer(na.omit(matches$line_number))
      )
      originals[[id]] <- source
    }

    src_file$file_lines <- file_lines(source, src_file$filename) %||%
      source$lines

    res[[filename]] <- src_file
  }
  res
}

# The lines of `filename` in the sections of a source split on its `#line`
# directives, each at the line number of its directive, or `NULL` if no section
# is from `filename`. Lines between sections are empty.
file_lines <- function(source, filename) {
  sections <- which(names(source$split) == filename)
  if (!length(sections)) {
    return(NULL)
  }
  lines <- character()
  for (i in sections) {
    section <- source$split[[i]]
    lines[source$line_numbers[[i]] - 1L + seq_along(section)] <- section
  }
  lines[is.na(lines)] <- ""
  lines
}

per_line <- function(coverage) {
  files <- traced_files(coverage)
  lines <- collapse_lines(tally_coverage(coverage, by = "line"))

  structure(
    Map(
      function(file, filename) {
        values <- rep(NA_real_, length.out = length(file$file_lines))
        file_lines <- lines[lines$filename == filename, , drop = FALSE]
        values[file_lines$line] <- file_lines$value
        structure(
          list(file = file, coverage = values),
          class = "line_coverage"
        )
      },
      files,
      names(files)
    ),
    class = "line_coverages"
  )
}

is_windows <- function() {
  .Platform$OS.type == "windows"
}

# Signal errors, warnings and messages formatted by cli without needing rlang.
# `message` is a cli bullet vector interpolated in `.envir`; `output` lines
# (e.g. from an external command or server) are appended as is; `...` adds
# condition fields.
covr_abort <- function(
  message,
  ...,
  output = NULL,
  class = NULL,
  .envir = parent.frame()
) {
  stop(structure(
    list(
      message = cnd_message(cli::format_error, message, output, .envir),
      call = NULL,
      ...
    ),
    class = c(class, "error", "condition")
  ))
}

covr_warn <- function(
  message,
  ...,
  output = NULL,
  class = NULL,
  .envir = parent.frame()
) {
  warning(structure(
    list(
      message = cnd_message(cli::format_warning, message, output, .envir),
      call = NULL,
      ...
    ),
    class = c(class, "warning", "condition")
  ))
}

# Messages can be only `output`, e.g. a command's output shown as it is.
covr_inform <- function(
  message = NULL,
  output = NULL,
  .envir = parent.frame()
) {
  base::message(structure(
    list(
      message = paste0(
        cnd_message(cli::format_message, message, output, .envir),
        "\n"
      ),
      call = NULL
    ),
    class = c("message", "condition")
  ))
}

# The deprecated functions that have warned in this session.
deprecation_warned <- new.env(parent = emptyenv())

# Warn that `old()` is deprecated in favor of `new()`, once per session. With
# `interactive_only = TRUE`, only warn in interactive sessions, for functions
# that scripts such as CI workflows commonly call.
warn_deprecated <- function(old, new, interactive_only = FALSE) {
  if (interactive_only && !rlang::is_interactive()) {
    return(invisible())
  }
  if (isTRUE(deprecation_warned[[old]])) {
    return(invisible())
  }
  deprecation_warned[[old]] <- TRUE
  covr_warn(c(
    "{.fn {old}} is deprecated.",
    i = "Use {.fn {new}} instead."
  ))
}

cnd_message <- function(format, message, output, .envir) {
  if (!is.null(message)) {
    message <- format(message, .envir = .envir)
  }
  paste(c(message, output), collapse = "\n")
}

as_package <- function(path) {
  input <- path
  path <- normalize_path(path)
  if (!file.exists(path)) {
    covr_abort(c(
      "{.arg path} must be an existing directory.",
      x = "{.path {input}} doesn't exist."
    ))
  }
  root <- package_root(path)

  if (is.null(root)) {
    covr_abort("Can't find a package in {.path {path}}.")
  }

  res <- read_description(file.path(root, "DESCRIPTION"))
  res$path <- root

  res
}

package_root <- function(path) {
  stopifnot(is.character(path))

  has_description <- function(path) {
    file.exists(file.path(path, "DESCRIPTION"))
  }
  is_root <- function(path) {
    identical(path, dirname(path))
  }

  path <- normalize_path(path)
  while (!is_root(path) && !has_description(path)) {
    path <- dirname(path)
  }

  if (is_root(path)) {
    NULL
  } else {
    path
  }
}

is_installed_package <- function(path) {
  file.exists(file.path(path, "Meta", "package.rds"))
}

# The directory of the source the installed package `package` was installed
# from, the parent of the `R` directory with the files in the srcrefs of its
# `traces`, or `NULL` if it was installed without srcrefs. The namespace can
# also have functions with srcrefs from elsewhere, e.g. re-exported functions
# of other packages, which can outnumber its own. The srcfile of an installed
# package starts with the line that sets its `.packageName`, which identifies
# the files of the package; if there are none, this is the directory with the
# most traces.
installed_source_path <- function(traces, package) {
  files <- vcapply(traces, function(x) {
    get_source_filename(x$srcref, full.names = TRUE)
  })
  own <- vlapply(traces, function(x) {
    is_package_source(attr(x$srcref, "srcfile"), package)
  })
  in_r <- grepl("/R/", files, fixed = TRUE)
  if (any(own & in_r)) {
    files <- files[own & in_r]
  } else {
    files <- files[in_r]
  }
  if (length(files) == 0) {
    return(NULL)
  }
  dirs <- sub("^(.*)/R/.*$", "\\1", files)
  names(which.max(table(dirs)))
}

is_package_source <- function(srcfile, package) {
  original <- if (is.environment(srcfile)) srcfile$original
  lines <- if (is.environment(original)) original$lines
  length(lines) > 0L &&
    identical(lines[[1L]], paste0('.packageName <- "', package, '"'))
}

read_description <- function(path) {
  if (!length(path) || !file.exists(path)) {
    covr_abort("Can't find a DESCRIPTION file at {.path {path}}.")
  }

  res <- as.list(read.dcf(path)[1, ])
  names(res) <- tolower(names(res))
  res
}

clean_objects <- function(path) {
  files <- list.files(
    file.path(path, "src"),
    pattern = rex::rex(".", or("o", "sl", "so", "dylib", "a", "dll"), end),
    recursive = TRUE
  )
  # cargo rebuilds what it needs, but doesn't notice when the libraries built
  # by build scripts (e.g. savvy's) are removed from its `target` directory, so
  # leave the directories of Rust code's dependencies and build output alone.
  if (length(rust_manifests(path))) {
    files <- files[!in_rust_dependency_dir(files)]
  }
  files <- file.path(path, "src", files)
  unlink(files, expand = FALSE)

  invisible(files)
}


is_na <- function(x) {
  !is.null(x) && !is.symbol(x) && is.na(x)
}

is_brace <- function(x) {
  is.symbol(x) && as.character(x) == "{"
}

# A mockable `requireNamespace()`, so tests can simulate a missing package.
is_installed <- function(pkg) {
  requireNamespace(pkg, quietly = TRUE)
}

# from https://github.com/wch/r-source/blob/2065bd3c09813949e9fa7236d167f1b7ed5c8ba3/src/library/tools/R/check.R#L4134-L4137
env_path <- function(...) {
  paths <- c(...)
  paste(paths[nzchar(paths)], collapse = .Platform$path.sep)
}

normalize_path <- function(x) {
  path <- normalizePath(x, winslash = "/", mustWork = FALSE)
  # Strip trailing slashes as they are invalid on windows, but keep those of
  # roots: "/" and "C:/" (which, unlike "C:", is not relative to a directory).
  root <- grepl("^([A-Za-z]:)?/+$", path)
  path[!root] <- sub("/+$", "", path[!root])
  path[root] <- sub("/+$", "/", path[root])
  path
}

# Settings that are given as an option or as an environment variable are read
# in this order: the option, then the environment variable (if it is not
# empty), then the default.
string_setting <- function(option, envvar, default) {
  getOption(option) %||% non_empty(Sys.getenv(envvar, "")) %||% default
}

# Like `string_setting()` for a logical setting, which can be given as `TRUE`
# or `FALSE`, or as a string: "true", "t", "yes" or "1", and "false", "f", "no"
# or "0", in any case. An invalid value is ignored with a warning, as if it
# was not set.
logical_setting <- function(option, envvar, default) {
  value <- getOption(option)
  if (!is.null(value)) {
    parsed <- parse_logical(value)
    if (!is.na(parsed)) {
      return(parsed)
    }
    covr_warn(c(
      "Ignoring invalid value {.val {value}} of option {.code {option}}.",
      i = logical_hint
    ))
  }
  value <- non_empty(Sys.getenv(envvar, ""))
  if (!is.null(value)) {
    parsed <- parse_logical(value)
    if (!is.na(parsed)) {
      return(parsed)
    }
    covr_warn(c(
      "Ignoring invalid value {.val {value}} of environment variable {.envvar {envvar}}.",
      i = logical_hint
    ))
  }
  default
}

logical_hint <- paste0(
  "Use {.code TRUE}, {.code FALSE}, or a string that is one of ",
  "{.val true}, {.val t}, {.val yes}, {.val 1}, {.val false}, {.val f}, ",
  "{.val no} or {.val 0}, in any case."
)

# `TRUE` or `FALSE`, or `NA` if `x` isn't one of the accepted spellings
parse_logical <- function(x) {
  if (is.logical(x) && length(x) == 1L) {
    return(x)
  }
  x <- tolower(trimws(as.character(x)))
  if (length(x) != 1L) {
    NA
  } else if (x %in% c("true", "t", "yes", "1")) {
    TRUE
  } else if (x %in% c("false", "f", "no", "0")) {
    FALSE
  } else {
    NA
  }
}

non_empty <- function(x) {
  if (nzchar(x)) x
}

is_absolute_path <- function(x) {
  grepl("^(/|~|[A-Za-z]:|\\\\\\\\)", x)
}

temp_dir <- function() {
  normalize_path(tempdir())
}
temp_file <- function(pattern = "file", tmpdir = temp_dir(), fileext = "") {
  normalize_path(tempfile(pattern, tmpdir, fileext))
}

is_string <- function(x) {
  is.character(x) && length(x) == 1L && !is.na(x) && nzchar(x)
}

# `normalize_path()`, which leaves relative paths that don't exist relative on
# Unix, but relative to the working directory. The symlinks of the directories
# are resolved even if the path itself doesn't exist, as `normalizePath()`
# leaves such paths as they are on Unix, so a path that doesn't exist yet is
# the same as one that does, like its root.
absolute_path <- function(path) {
  path <- path.expand(path)
  relative <- !grepl("^(/|\\\\|[A-Za-z]:)", path)
  path[relative] <- file.path(getwd(), path[relative])
  path <- normalize_path(path)
  missing <- !is.na(path) & !file.exists(path)
  path[missing] <- vcapply(path[missing], resolve_missing)
  path
}

# Resolve relative source names where they were read, not where the code runs.
source_path <- function(filename, wd) {
  if (is_string(wd) && !is_absolute_path(filename)) {
    filename <- file.path(wd, filename)
  }
  paths <- the$source_paths
  if (is.null(paths)) {
    return(absolute_path(filename))
  }
  path <- paths[[filename]]
  if (is.null(path)) {
    path <- absolute_path(filename)
    paths[[filename]] <- path
  }
  path
}

# A relative path sourced in another working directory also needs to be
# disambiguated in reports and exclusions. Don't change the user's srcfile.
counter_srcref <- function(ref) {
  src <- attr(ref, "srcfile")
  if (
    isTRUE(src$isFile) &&
      !identical(src$wd, the$source_dir) &&
      is_string(src$filename) &&
      !is_absolute_path(src$filename)
  ) {
    path <- source_path(src$filename, src$wd)
    attr(ref, "srcfile") <- srcfilealias(path, src)
  }
  ref
}

# The (normalized, absolute) `path` that doesn't exist, with the symlinks of its
# deepest directory that exists resolved.
resolve_missing <- function(path) {
  rest <- character()
  while (!file.exists(path) && dirname(path) != path) {
    rest <- c(basename(path), rest)
    path <- dirname(path)
  }
  paste(c(sub("/+$", "", normalize_path(path)), rest), collapse = "/")
}

# The absolute paths of the files `path`, with the symlinks of their
# directories resolved, but not those of the files, which can be links to
# files elsewhere, so files in one directory stay in it.
absolute_file_path <- function(path) {
  dir <- absolute_path(dirname(path))
  paste0(sub("/+$", "", dir), "/", basename(path))
}

# The name of the files of reports: the package's name, or "coverage" for the
# coverage of none or of several packages, whose names can be too long for a
# file name.
get_package_name <- function(x) {
  pkg <- attr(x, "package")$package
  if (length(pkg) == 1L) pkg else "coverage"
}

# The name of the package of the coverage `x`, the names of its packages
# separated by `sep` if it has several (see `coverage_package()`), or `NULL`.
package_label <- function(x, sep = ", ") {
  pkg <- attr(x, "package")$package
  if (!is.null(pkg)) paste(pkg, collapse = sep)
}

# The directory of the package of the coverage `x`, or for the coverage of
# several packages, the directory its file names are relative to, or that
# contains all of them if they are absolute.
coverage_base_path <- function(x) {
  path <- attr(x, "package")$path
  if (length(path) > 1L) attr(x, "root") %||% common_path(path) else path
}

# The `files` (file names as in `tally_coverage()`) of each package of the
# coverage `x`, named by package. The files of the coverage of one package, or
# of none, are in one group, named by the package or "", as are files of the
# coverage of several packages that are in none of them.
file_packages <- function(x, files) {
  pkg <- attr(x, "package")
  if (length(pkg$package) <= 1L) {
    return(stats::setNames(list(files), pkg$package %||% ""))
  }
  root <- attr(x, "root")
  dirs <- sub("/*$", "/", to_relative_path(pkg$path, root))
  # A package in the root directory contains the files relative to it
  at_root <- if (is.null(root)) {
    rep(FALSE, length(dirs))
  } else {
    sub("/+$", "", pkg$path) == sub("/+$", "", root)
  }
  dirs[at_root] <- ""
  absolute <- grepl("^(/|[A-Za-z]:)", files)
  # Each file is in the deepest package that contains it, as packages can be
  # in the directory of another
  owner <- vapply(
    seq_along(files),
    function(i) {
      inside <- which(
        startsWith(files[[i]], dirs) & !(at_root & absolute[[i]])
      )
      if (length(inside)) inside[[which.max(nchar(dirs[inside]))]] else 0L
    },
    integer(1)
  )
  groups <- lapply(seq_along(dirs), function(i) files[owner == i])
  names(groups) <- pkg$package
  groups[[length(groups) + 1L]] <- files[owner == 0L]
  names(groups)[[length(groups)]] <- ""
  groups[lengths(groups) > 0]
}

# The tally `df` of the coverage `x` (see `tally_coverage()`), with the
# functions of the coverage of several packages named `pkg::fun`, as functions
# of different packages can have the same name.
qualify_functions <- function(x, df) {
  if (is.null(df) || length(attr(x, "package")$package) < 2L) {
    return(df)
  }
  groups <- file_packages(x, unique(as.character(df$filename)))
  pkg <- rep(names(groups), lengths(groups))[
    match(df$filename, unlist(groups))
  ]
  functions <- as.character(df$functions)
  named <- !is.na(pkg) & nzchar(pkg) & !is.na(functions)
  functions[named] <- paste0(pkg[named], "::", functions[named])
  df$functions <- functions
  df
}

get_source_filename <- function(
  x,
  full.names = FALSE,
  unique = TRUE,
  normalize = FALSE
) {
  res <- getSrcFilename(x, full.names, unique)
  if (length(res) == 0) {
    return("")
  }
  if (normalize) {
    return(normalize_path(res))
  }
  res
}

vcapply <- function(X, FUN, ...) vapply(X, FUN, ..., FUN.VALUE = character(1))
vdapply <- function(X, FUN, ...) vapply(X, FUN, ..., FUN.VALUE = numeric(1))
viapply <- function(X, FUN, ...) vapply(X, FUN, ..., FUN.VALUE = integer(1))
vlapply <- function(X, FUN, ...) vapply(X, FUN, ..., FUN.VALUE = logical(1))

# Names of the bindings in `env` that can be read without side effects: active
# bindings run arbitrary code (which can fail) when they are read. With
# `the$skip_lazy_load`, promises to read the saved code of a package that
# haven't been forced are left out too (see `restore_counters()`).
inactive_names <- function(env) {
  nms <- ls(env, all.names = TRUE)
  nms <- nms[!vlapply(nms, bindingIsActive, env = env)]
  if (isTRUE(the$skip_lazy_load)) {
    nms <- nms[!vlapply(nms, is_lazy_load_promise, env = env)]
  }
  nms
}

# Like `eapply(env, FUN, all.names = TRUE)`, but without reading active
# bindings.
eapply_inactive <- function(env, FUN) {
  nms <- inactive_names(env)
  res <- lapply(nms, function(nm) FUN(get(nm, envir = env, inherits = FALSE)))
  names(res) <- nms
  res
}
