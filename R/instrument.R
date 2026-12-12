# Instrument and byte-compile an installed package once, rather than every time
# a process loads it.
#
# `package_coverage()` installs the package without byte-compiling it, then
# starts an R process (see `instrument_installed_package()`) that loads the
# namespace from the lazy-load database that `R CMD INSTALL` wrote, as
# `tools:::code2LazyLoadDB()` does when it builds the database, instruments
# and byte-compiles its functions in place and writes the database again, next
# to the original. The keys, source references and functions of the traces are
# saved with it, and the loader script (see `add_hooks()`) reads that database
# and restores the counters instead of tracing the namespace each time it is
# loaded.
# Instrumented code identifies its trace by the key string, so it can be saved
# in the database (see `covr_count()` in src/count.c).

# Run `instrument_installed_package()` in a new R process, like `R CMD
# INSTALL` is run, as it loads the package. Returns the file with the counters
# of the traces, or `NULL` if the package is left as installed and should be
# instrumented when it is loaded: with a warning if the process failed.
instrument_package <- function(
  pkg,
  install_path,
  record_tests = isTRUE(getOption("covr.record_tests", FALSE)),
  full_traversal = FALSE,
  branch_coverage = isTRUE(getOption("covr.branch_coverage", FALSE))
) {
  job <- start_instrument(
    pkg,
    install_path,
    record_tests = record_tests,
    full_traversal = full_traversal,
    branch_coverage = branch_coverage
  )
  # An interrupt or error while waiting must not leave the process running, to
  # write files after they are read and removed
  done <- FALSE
  on.exit(if (!done) cancel_instrument(list(job)), add = TRUE)
  status <- process_status(job$pid, wait = TRUE)
  done <- TRUE
  finish_instrument(job, status)
}

# The exit status of the background process `pid`, `NA` if it is still
# running and `wait` is `FALSE`, or -1 if it was killed by a signal. On Unix,
# `sys::exec_status()` gives the status as `waitpid()` does, with the exit
# status in its second byte and the signal in its first, so a signal is not an
# error. With `wait`, the process is polled from R rather than waited for by
# `sys::exec_status(wait = TRUE)`, which swallows an interrupt and returns `NA`
# while the process is still running, so Ctrl-C stops waiting. Each poll of a
# running process takes 100 ms in sys.
process_status <- function(pid, wait = TRUE) {
  repeat {
    status <- tryCatch(
      sys::exec_status(pid, wait = FALSE),
      error = function(e) -1L
    )
    if (!is.na(status) || !wait) {
      break
    }
    Sys.sleep(0.01)
  }
  if (!is.na(status) && !is_windows()) {
    status <- if (status %% 256L != 0L) -1L else status %/% 256L
  }
  status
}

# Start the process of `instrument_package()` in the background, without a
# shell. The process doesn't save traces of the instrumented packages it
# loads, e.g. those that the package imports, whether they are dormant (no
# `COVR_TRACE_DIR`) or have a `trace_dir` of their own (see
# `trace_dir_setting()`).
start_instrument <- function(
  pkg,
  install_path,
  record_tests = isTRUE(getOption("covr.record_tests", FALSE)),
  full_traversal = FALSE,
  branch_coverage = isTRUE(getOption("covr.branch_coverage", FALSE))
) {
  output <- temp_file("covr_instrument_", fileext = c(".out", ".err"))
  # Loading the packages that this one imports, which can have Rust code that
  # writes its counts when the process exits, would write them to the working
  # directory
  profile <- temp_file("covr_instrument_", fileext = ".profraw")
  args <- c(
    "--vanilla",
    "--no-echo",
    "-e",
    "covr:::instrument_main()",
    "--args",
    pkg$package,
    install_path,
    record_tests,
    isTRUE(full_traversal),
    branch_coverage
  )
  pid <- withr::with_envvar(
    c(
      R_DEFAULT_PACKAGES = "datasets,utils,grDevices,graphics,stats,methods",
      R_LIBS = env_path(install_path, .libPaths()),
      COVR_TRACE_DIR = NA,
      COVR_INSTRUMENTING = "true",
      LLVM_PROFILE_FILE = profile
    ),
    sys::exec_background(
      rterm_binary(),
      args,
      std_out = output[[1]],
      std_err = output[[2]]
    )
  )
  list(
    pkg = pkg,
    install_path = install_path,
    pid = pid,
    output = output,
    profile = profile
  )
}

# The lines of the output `file` of a process of `start_instrument()` that
# exited. On Windows the file can still be open for a moment after the process
# exits, e.g. by an antivirus scanner, so reading it is retried for a while.
# The output only explains a failure, so it is left out if it can't be read.
read_output <- function(file) {
  for (i in seq_len(50)) {
    if (!file.exists(file)) {
      return(character())
    }
    lines <- tryCatch(
      suppressWarnings(readLines(file, warn = FALSE)),
      error = function(e) NULL
    )
    if (!is.null(lines)) {
      return(lines)
    }
    Sys.sleep(0.1)
  }
  paste("Can't read", file)
}

# The result of the process `job` of `start_instrument()` that exited with
# `status`. Anything that a process that failed, e.g. was killed, wrote is
# removed, so the package is left as installed.
finish_instrument <- function(job, status) {
  # `status` is of a process that exited, so it has written its output and, on
  # Windows, let go of the files
  force(status)
  pkg_name <- job$pkg$package
  output <- unlist(lapply(job$output, read_output))
  unlink(c(job$output, job$profile), expand = FALSE)
  file <- instrumented_counters_file(pkg_name, job$install_path)
  if (identical(status, 0L) && file.exists(file)) {
    return(file)
  }
  unlink(instrument_files(job), expand = FALSE)
  # The package can't be instrumented ahead of time
  if (!identical(status, instrument_skipped)) {
    covr_warn(
      c(
        "Can't instrument the installed package {.pkg {pkg_name}} ahead of time.",
        i = "It is instrumented each time it is loaded instead.",
        i = "Output: {.val {utils::tail(output, failure_lines())}}"
      ),
      class = "covr_instrument_failed"
    )
  }
  NULL
}

# The files the process `job` of `start_instrument()` writes: the instrumented
# lazy load database of the package and its counters.
instrument_files <- function(job) {
  pkg_name <- job$pkg$package
  c(
    paste0(instrumented_db_base(pkg_name, job$install_path), c(".rdb", ".rdx")),
    instrumented_counters_file(pkg_name, job$install_path)
  )
}

# Stop the processes of the `jobs` of `start_instrument()` that are still
# running, i.e. that have no `status`, and remove what all of them wrote, when
# an error or an interrupt stops waiting for them. Otherwise they would go on
# to instrument a library whose packages were restored.
cancel_instrument <- function(jobs) {
  for (job in jobs) {
    if (is.null(job$status)) {
      tools::pskill(job$pid, tools::SIGKILL)
      process_status(job$pid, wait = TRUE)
    }
    unlink(
      c(job$output, job$profile, instrument_files(job)),
      expand = FALSE
    )
  }
  invisible()
}

# Whether a package is instrumented after it is installed, rather than when it
# is loaded: `options(covr.install_instrument = FALSE)`, or the environment
# variable `COVR_INSTALL_INSTRUMENT=false`.
install_instrument <- function() {
  logical_setting(
    "covr.install_instrument",
    "COVR_INSTALL_INSTRUMENT",
    default = TRUE
  )
}

# The exit status of the process that instruments a package when it leaves the
# package as installed.
instrument_skipped <- 2L

# The base of the lazy-load database of the instrumented code, next to the
# database of the installed code.
instrumented_db_base <- function(pkg_name, lib) {
  file.path(lib, pkg_name, "R", paste0(pkg_name, ".covr"))
}

instrumented_counters_file <- function(pkg_name, lib) {
  file.path(lib, pkg_name, "R", "covr_counters.rds")
}

# The entry point of the process started by `instrument_package()`.
instrument_main <- function() {
  args <- commandArgs(trailingOnly = TRUE)
  options(
    covr.record_tests = as.logical(args[[3]]),
    covr.full_traversal = as.logical(args[[4]]),
    covr.branch_coverage = as.logical(args[[5]])
  )
  if (
    !instrument_installed_package(
      args[[1]],
      args[[2]]
    )
  ) {
    quit(save = "no", status = instrument_skipped)
  }
  invisible()
}

# Instrument and byte-compile the functions of the installed package
# `pkg_name` in the library `lib`, rewrite its lazy-load database with them
# and save the counters. Returns `FALSE`, leaving the package as installed, if
# its namespace is not just what is in the database, or the database can't be
# read (see `read_code_db()`).
instrument_installed_package <- function(pkg_name, lib) {
  base <- file.path(lib, pkg_name, "R", pkg_name)
  if (
    !file.exists(paste0(base, ".rdb")) || has_sysdata_functions(pkg_name, lib)
  ) {
    return(FALSE)
  }
  map <- readRDS(paste0(base, ".rdx"))
  objects <- read_code_db(base, map)
  if (is.null(objects)) {
    return(FALSE)
  }

  # Like `tools:::code2LazyLoadDB()`, this doesn't run `.onLoad()` or load
  # the package's compiled code. It loads the packages it imports, whose
  # loader scripts set the options of their own instrumentation if they are
  # instrumented packages, so the options of this one are set again.
  opts <- lapply(
    stats::setNames(
      nm = c("covr.record_tests", "covr.full_traversal", "covr.branch_coverage")
    ),
    getOption
  )
  ns <- suppressPackageStartupMessages(
    loadNamespace(pkg_name, lib.loc = lib, partial = TRUE)
  )
  options(opts)
  register_namespace(pkg_name, ns)
  bind_delayed <- load_code_db(objects, base, ns)
  trace_environment(ns, scope = pkg_name)
  compiled <- !isFALSE(package_byte_compile(pkg_name, lib))
  if (compiled) {
    compile_replacements(scope_entry(pkg_name)$replacements)
  }
  # Whether a `.Call` that `.onLoad()` defines would mask the saved counters,
  # for `restore_counters()`. Byte-compiled code calls the `.Call` primitive
  # directly, as the compiler inlines base functions that the namespace
  # doesn't define. Check while the promises of the package's code are
  # placeholders, as `dot_call()` would force one named `.Call`.
  maskable <- !compiled && identical(dot_call(ns), as.symbol(".Call"))
  delayed <- bind_delayed()

  # The functions hold promises that read the original database, which is left
  # as it is: the new one is written next to it, and the loader script that
  # `add_hooks()` writes reads it. A process that fails before then leaves a
  # package that still works as installed.
  new_base <- instrumented_db_base(pkg_name, lib)
  counters_file <- instrumented_counters_file(pkg_name, lib)
  done <- FALSE
  on.exit(
    if (!done) {
      unlink(
        c(paste0(new_base, c(".rdb", ".rdx")), counters_file),
        expand = FALSE
      )
    },
    add = TRUE
  )
  make_lazy_load_db <- get("makeLazyLoadDB", envir = asNamespace("tools"))
  make_lazy_load_db(ns, new_base, compress = map$compressed)
  # Only the traces of this package: the namespaces it imports can be
  # instrumented packages too, whose traces are saved by their own process.
  counters <- list2env(scope_counters(pkg_name), parent = emptyenv())
  counters <- portable_srcfiles(counters)
  # Counters that record tests only call `.Call` when counting branches.
  attr(counters, "maskable") <- maskable &&
    (!isTRUE(getOption("covr.record_tests", FALSE)) ||
      !is.null(counters[["branches"]]))
  attr(counters, "delayed") <- delayed
  saveRDS(counters, counters_file)
  done <- TRUE
  TRUE
}

# The objects in the lazy-load database `base` of the code of a package, whose
# map (the `.rdx` file) is `map`, by name, serialized: as `lazyLoadDBfetch()`
# reads them, before it unserializes them. The namespace information is left
# out, as the loader script of the package leaves it out (see
# `load_code_db()`). `NULL` if they can't be read here, which doesn't happen
# for the databases of `R CMD INSTALL`: it writes them in R's XDR format,
# compressed with zlib (see `tools:::code2LazyLoadDB()`).
read_code_db <- function(base, map) {
  compressed <- map$compressed
  if (!isTRUE(compressed) && !isFALSE(compressed)) {
    return(NULL)
  }
  file <- paste0(base, ".rdb")
  db <- readBin(file, "raw", file.size(file))
  keys <- map$variables[names(map$variables) != ".__NAMESPACE__."]
  objects <- lapply(keys, function(key) {
    # The offset and length of the object, which starts with its length when
    # it is compressed
    if (compressed) {
      memDecompress(db[key[[1L]] + 4L + seq_len(key[[2L]] - 4L)], "gzip")
    } else {
      db[key[[1L]] + seq_len(key[[2L]])]
    }
  })
  xdr <- charToRaw("X\n")
  if (all(vlapply(objects, function(x) identical(x[1:2], xdr)))) {
    objects
  }
}

# Bind the `objects` of the code of a package, from `read_code_db()`, in its
# namespace `ns`, in place of the promises to read them that `lazyLoad()` made
# when it was loaded. `lazyLoadDBfetch()` forces the objects that are
# promises, made by `delayedAssign()` in the code of the package, so their
# code would run in this process and the instrumented code would hold their
# value, e.g. its process id or a connection that is closed when it exits
# (#808). Until the function that is returned binds them, unforced, these are
# active bindings that return `delayed_placeholder()`: `trace_environment()`
# doesn't read active bindings, and the compiler and `dot_call()` find their
# names in the namespace, rather than e.g. inlining base functions of the same
# name. The function returns their names, so the processes that load the
# package force them (see `restore_counters()`).
#
# The objects are unserialized with the hook of `lazyLoad()`, which restores
# the environments they reference, so the source files they share are the
# same. The promises to read the lines of these source files keep the frame of
# `lazyLoadDBexec()`, which references this one, with all the objects, so
# their lines are read before they are saved (see `force_srcfiles()`).
load_code_db <- function(objects, base, ns) {
  envhook <- lazyLoadDBexec(base, function(db) db$envhook)
  delayed <- vlapply(objects, is_serialized_promise)
  values <- lapply(objects[!delayed], unserialize, refhook = envhook)
  force_srcfiles(values)
  list2env(values, ns)
  # Each promise as the only element of a list, which doesn't force it
  promises <- lapply(objects[delayed], function(x) {
    promise <- unserialize(wrap_serialized(x), refhook = envhook)
    force_srcfiles(promise)
    promise
  })
  for (name in names(promises)) {
    rm(list = name, envir = ns)
    makeActiveBinding(name, delayed_placeholder, ns)
  }
  function() {
    for (name in names(promises)) {
      rm(list = name, envir = ns)
      list2env(stats::setNames(promises[[name]], name), ns)
    }
    names(promises)
  }
}

# The value of the promises of a package's code while it is instrumented and
# compiled (see `load_code_db()`): a function, so `dot_call()` finds that the
# counters can't call `.Call` by name if one of them is named `.Call`.
delayed_placeholder <- function() {
  function(...) NULL
}

# Where the object serialized in `x`, in R's XDR format, starts: after the
# header, which has the native encoding from version 3 of the format.
serialized_object_start <- function(x) {
  version <- readBin(x[3:6], "integer", endian = "big")
  if (version == 2L) {
    15L
  } else {
    19L + readBin(x[15:18], "integer", endian = "big")
  }
}

# Whether the object serialized in `x` is a promise: the lowest byte of the
# flags that it starts with is its type, which is 5 (`PROMSXP`).
is_serialized_promise <- function(x) {
  start <- serialized_object_start(x)
  flags <- readBin(x[start + 0:3], "integer", endian = "big")
  bitwAnd(flags, 255L) == 5L
}

# `x`, a serialized promise, as the only element of a list. Unserializing the
# promise itself would return it as a value, which R forces when it is used,
# while the promises in a list are bound unforced by `list2env()`, as
# `lazyLoad()` does for the promises in environments.
wrap_serialized <- function(x) {
  start <- serialized_object_start(x)
  # The flags of a list (`VECSXP`) without attributes, and its length
  header <- writeBin(c(19L, 1L), raw(), endian = "big")
  c(x[seq_len(start - 1L)], header, x[start:length(x)])
}

# `loadNamespace()` unregisters the namespace when it returns after loading the
# code of a package, as it only does that to write the lazy-load database. The
# functions in the database are only read when they are first used, and refer
# to their namespace by name, so without it a full `loadNamespace()` of the
# package, which runs `.onLoad()` and loads its compiled code, would give them a
# second namespace. There is no other way to register a namespace than the
# internal function that `loadNamespace()` uses.
register_namespace <- function(pkg_name, ns) {
  eval(as.call(list(
    as.name(".Internal"),
    as.call(list(as.name("registerNamespace"), pkg_name, ns))
  )))
  invisible()
}

# Functions in `R/sysdata.rda` are only in the namespace once it is loaded, so
# they can't be instrumented in the lazy-load database of the code.
has_sysdata_functions <- function(pkg_name, lib) {
  base <- file.path(lib, pkg_name, "R", "sysdata")
  if (!file.exists(paste0(base, ".rdb"))) {
    return(FALSE)
  }
  if (isTRUE(getOption("covr.full_traversal"))) {
    return(TRUE)
  }
  env <- new.env()
  lazyLoad(base, env)
  for (name in ls(env, all.names = TRUE)) {
    x <- env[[name]]
    if (is.function(x) || is.environment(x) || isS4(x)) {
      return(TRUE)
    }
  }
  FALSE
}

# The `ByteCompile` field of the package as `R CMD INSTALL` reads it, or `NA`
# if it has none.
package_byte_compile <- function(pkg_name, lib) {
  desc <- readRDS(file.path(lib, pkg_name, "Meta", "package.rds"))$DESCRIPTION
  value <- trimws(desc["ByteCompile"])
  if (value %in% c("1", "yes", "Yes", "true", "True", "TRUE", "T")) {
    TRUE
  } else if (value %in% c("0", "no", "No", "false", "False", "FALSE", "F")) {
    FALSE
  } else {
    NA
  }
}

# Byte-compile the instrumented functions in place, so that references to them,
# e.g. from methods tables and R6 generators, keep their compiled versions.
compile_replacements <- function(replacements) {
  for (r in replacements) {
    compile_in_place(r$target_value)
  }
  invisible()
}

compile_in_place <- function(fun) {
  if (is.function(fun) && !is.primitive(fun)) {
    compiled <- tryCatch(compiler::cmpfun(fun), error = function(e) NULL)
    if (is.function(compiled)) {
      .Call(covr_reassign_function, fun, compiled)
    }
  }
  invisible()
}

# Called from the loader script of an instrumented package (see
# `add_hooks()`), in place of `trace_environment()`: the counters of the traces
# in the code that was saved by `instrument_installed_package()`.
#
# The hook runs after `.onLoad()`, which can create or replace functions in the
# namespace (e.g. with `assign()`, `delayedAssign()` or `memoise::memoise()`).
# These are not in the saved code, so `trace_environment()` instruments the
# functions that are not instrumented yet, as when the namespace is loaded
# again by `pkgload::load_all()`. The same happens for a package that is
# loaded again in the same process. Bindings that are still promises to read
# the saved code are not forced for that, which would read all the functions
# of the package. The promises made by the package's code are forced though,
# so the functions they make are instrumented (see `force_delayed()`).
#
# The counters are restored into the scope of the package, so the counters of
# other packages that are restored in the same process are kept (#786).
restore_counters <- function(ns, file) {
  # The loader script reads the instrumented code, which needs its counters.
  if (!file.exists(file)) {
    covr_abort(
      "Can't find the counters of the instrumented package at {.path {file}}."
    )
  }
  scope <- env_scope(ns)
  entry <- scope_entry(scope)
  # As in `trace_environment()`, the counters of a namespace that is already
  # restored are kept.
  if (identical(entry$env, ns)) {
    return(invisible())
  }
  saved <- readRDS(file)
  check_saved_dot_call(ns, saved)
  # A namespace loaded again, from this library or another, e.g. an instrumented
  # copy of the package, saves the counts of the earlier one, which the counters
  # of its own file replace (see `trace_environment()`).
  if (!is.null(entry$env) && !is.null(entry$trace_dir)) {
    try(save_trace_and_clear(entry$trace_dir, scope), silent = TRUE)
  }
  # Before the counters are cleared, so what the promises run isn't counted
  force_delayed(ns, attr(saved, "delayed"))
  clear_counters(scope)
  entry$replacements <- list()
  add_saved_counters(saved)
  # For `process_trace()`, which only saves the counts of these counters
  entry$counters_file <- file
  entry$counters_keys <- setdiff(
    ls(saved, all.names = TRUE),
    c("tests", "branches")
  )
  entry$env <- ns
  trace_unforced_environment(ns, scope)
  invisible()
}

# Force the promises that the code of the package `ns` made, which are named
# `delayed` (see `load_code_db()`), as when the package is instrumented when it
# is loaded, so `trace_unforced_environment()` instruments the functions they
# make. Those that `.onLoad()` removed or replaced with active bindings, which
# run code when they are read, are left alone. One that fails is left unforced,
# so the package gets its error when it uses it, and from R 4.6
# `trace_unforced_environment()` leaves it out rather than failing.
force_delayed <- function(ns, delayed) {
  for (name in delayed) {
    if (
      exists(name, envir = ns, inherits = FALSE) &&
        !bindingIsActive(name, ns)
    ) {
      tryCatch(
        get(name, envir = ns, inherits = FALSE),
        error = function(e) NULL
      )
    }
  }
}

# The saved code was instrumented before `.onLoad()` ran, so unless it was
# byte-compiled or the package's R code defines `.Call` (see `dot_call()`), its
# counters call `.Call` by name. A `.Call` function that `.onLoad()` defines
# would be called by them instead, so this is an error. Errors in onLoad hooks
# are only printed, as `loadNamespace()` runs them in `try()`, so it is also
# saved in place of the trace of the process (see `save_trace()`), which
# `package_coverage()` reports.
check_saved_dot_call <- function(ns, saved) {
  if (
    isTRUE(attr(saved, "maskable")) &&
      identical(dot_call(ns), quote(base::.Call))
  ) {
    err <- tryCatch(
      covr_abort(c(
        "Can't measure the coverage of {.pkg {environmentName(ns)}}, as its {.code .onLoad()} defines a {.code .Call} function.",
        i = "The counters that covr added when the package was installed call {.code .Call}, so they would call this function instead of the base one.",
        i = "Define {.code .Call} in the package's R code instead, or set {.code options(covr.install_instrument = FALSE)}."
      )),
      error = identity
    )
    the$trace_error <- conditionMessage(err)
    stop(err)
  }
}

# `trace_environment()` without reading the bindings that are still promises to
# read the saved code, which `.onLoad()` replaces rather than forces.
trace_unforced_environment <- function(ns, scope) {
  the$skip_lazy_load <- TRUE
  on.exit(the$skip_lazy_load <- NULL)
  trace_environment(ns, scope)
}

# Whether `name` in `env` is a promise, that hasn't been forced, to read a
# value from a lazy-load database, as made by `lazyLoad()`, rather than one
# that was made by the package, e.g. with `delayedAssign()`. Before R 4.6,
# forced promises can't be told apart from unforced ones, and skipping them
# would miss functions that `.onLoad()` added to the objects they read (e.g.
# with R6's `$set()`), so all lazy-load promises are read, which is slower.
is_lazy_load_promise <- function(env, name) {
  isTRUE(binding_is_unforced_promise(env, name)) &&
    {
      # The expression of a promise, without forcing it
      expr <- do.call(substitute, list(as.name(name), env))
      is.call(expr) && identical(expr[[1L]], as.name("lazyLoadDBfetch"))
    }
}

# Add the `saved` counters that don't exist yet. The decisions of branch
# coverage are in an environment that can already exist, if functions were
# instrumented since the counters were cleared.
add_saved_counters <- function(saved) {
  counters <- as.list(saved, all.names = TRUE)
  saved_branches <- counters[["branches"]]
  counters <- counters[setdiff(
    names(counters),
    ls(.counters, all.names = TRUE)
  )]
  list2env(counters, .counters)
  if (
    is.environment(saved_branches) &&
      !identical(saved_branches, .counters$branches)
  ) {
    branches <- .counters$branches
    for (key in setdiff(
      ls(saved_branches, all.names = TRUE),
      ls(branches, all.names = TRUE)
    )) {
      branches[[key]] <- saved_branches[[key]]
    }
  }
  # The arms of decisions counted in C (see `arm_count()`)
  branches <- .counters$branches
  if (is.environment(branches)) {
    keys <- ls(branches, all.names = TRUE)
    register_count(unlist(lapply(keys, function(key) {
      arm_keys(key, length(branches[[key]]$value))
    })))
  }
  register_count(names(counters)[
    !vapply(counters, function(x) is.null(x$value), logical(1))
  ])
  invisible()
}
