#' Save covr results as a Markdown report
#'
#' `report_markdown()` saves a Markdown report with an overall summary, a
#' navigable file index, and the source of each file annotated with its line
#' and branch coverage.
#'
#' @param x a coverage dataset, defaults to running `package_coverage()`.
#' @param file The report filename.
#' @returns `report_markdown()` returns the absolute path of the report file,
#'   invisibly.
#' @examples
#' cov <- code_coverage(
#'   "add <- function(x, y) { x + y }",
#'   "add(1, 2)"
#' )
#' report_markdown(cov, file = tempfile(fileext = ".md"))
#' @export
report_markdown <- function(
  x = package_coverage(),
  file = file.path(tempdir(), paste0(get_package_name(x), "-report.md"))
) {
  data <- markdown_report_data(x)
  package_name <- package_label(x)
  percentage <- sprintf("%02.2f%%", data$overall)
  if (!is.null(data$branches_overall)) {
    percentage <- with_branch_percentage(
      percentage,
      sprintf("%02.2f%%", data$branches_overall)
    )
  }
  title <- if (is.null(package_name)) {
    paste0("Coverage - ", percentage)
  } else {
    paste0(package_name, " coverage - ", percentage)
  }
  file_ids <- markdown_header_ids(names(data$full))

  lines <- c(
    paste0("# ", title),
    "",
    "## Files",
    "",
    markdown_report_table(
      data$file_stats,
      data$full,
      file_ids,
      data$file_totals
    )
  )

  file_reports <- lapply(data$file_stats$File, function(source_file) {
    index <- match(source_file, names(data$full))
    c(
      "",
      paste0("## ", markdown_code_span(source_file)),
      "",
      markdown_source(data$full[[index]])
    )
  })
  lines <- c(lines, unlist(file_reports, use.names = FALSE))

  dir.create(dirname(file), recursive = TRUE, showWarnings = FALSE)
  file <- file.path(
    normalizePath(dirname(file), mustWork = TRUE),
    basename(file)
  )
  writeLines(lines, file)

  invisible(file)
}

# The overall coverage, file statistics and source lines for a Markdown report.
markdown_report_data <- function(x) {
  coverages <- per_line(x)
  full <- lapply(coverages, function(coverage) {
    values <- coverage$coverage
    values[is.na(values)] <- ""
    source <- coverage$file$file_lines
    source[is.na(source)] <- ""
    data.frame(
      line = seq_along(source),
      source = source,
      coverage = values,
      stringsAsFactors = FALSE
    )
  })
  names(full) <- names(coverages)
  names(full)[names(full) == ""] <- "<text>"

  # Keep branch details as text; the HTML report's branch helper uses htmltools.
  branches <- tally_coverage(x, by = "branch")
  if (NROW(branches)) {
    for (file in names(full)) {
      lines <- full[[file]]
      lines$taken <- rep(NA_integer_, NROW(lines))
      lines$total <- rep(NA_integer_, NROW(lines))
      lines$branch_details <- rep("", NROW(lines))
      file_branches <- branches[
        !is.na(branches$filename) &
          branches$filename == file &
          !is.na(branches$line),
        ,
        drop = FALSE
      ]

      for (line in unique(file_branches$line)) {
        row <- file_branches[file_branches$line == line, , drop = FALSE]
        line_index <- match(line, lines$line)
        if (is.na(line_index)) {
          next
        }
        taken <- sum(row$value > 0, na.rm = TRUE)
        total <- NROW(row)
        details <- paste0(row$label, "=", row$value)
        lines$taken[line_index] <- taken
        lines$total[line_index] <- total
        lines$branch_details[line_index] <- paste0(
          "branches ",
          taken,
          "/",
          total,
          " (",
          paste(details, collapse = ", "),
          ")"
        )
      }
      full[[file]] <- lines
    }
  }

  file_stats <- compute_file_stats(full)
  file_stats$File <- names(full)
  file_stats <- sort_file_stats(file_stats)

  file_totals <- NULL
  if (length(full) > 1L) {
    totals <- compute_file_stats(list(do.call(rbind, unname(full))))
    totals$File <- "Total"
    file_totals <- totals[names(file_stats)]
  }

  res <- list(
    overall = percent_coverage(x),
    full = full,
    file_stats = file_stats,
    file_totals = file_totals
  )
  if (NROW(branches)) {
    res$branches_overall <- sum(branches$value > 0, na.rm = TRUE) /
      NROW(branches) * 100
  }
  res
}

# The file statistics table, with links to the corresponding source sections.
markdown_report_table <- function(stats, files, file_ids, totals = NULL) {
  headers <- names(stats)
  lines <- c(
    paste0("| ", paste(headers, collapse = " | "), " |"),
    paste0("| ", paste(rep("---", length(headers)), collapse = " | "), " |")
  )
  rows <- stats
  if (!is.null(totals)) {
    rows <- rbind(rows, totals)
  }

  body <- vapply(seq_len(NROW(rows)), function(i) {
    values <- vapply(headers, function(header) {
      value <- as.character(rows[[header]][[i]])
      if (header == "File") {
        file_index <- match(value, names(files))
        if (!is.na(file_index)) {
          return(paste0(
            "[",
            markdown_code_span(value),
            "](#",
            file_ids[[file_index]],
            ")"
          ))
        }
      }
      markdown_escape(value)
    }, character(1))
    paste0("| ", paste(values, collapse = " | "), " |")
  }, character(1))
  c(lines, body)
}

# The GFM heading IDs used by file links, including suffixes for duplicates.
markdown_header_ids <- function(headers) {
  ids <- character(length(headers))
  for (i in seq_along(headers)) {
    id <- tolower(gsub("[^[:alnum:] -]", "", headers[[i]]))
    id <- gsub("[[:space:]]+", "-", id)
    if (!nzchar(id)) {
      id <- "section"
    }

    base <- id
    suffix <- 0L
    while (id %in% ids[seq_len(i - 1L)]) {
      suffix <- suffix + 1L
      id <- paste0(base, "-", suffix)
    }
    ids[[i]] <- id
  }
  ids
}

# The source lines for one file, with hit counts and branch details.
markdown_source <- function(lines) {
  if (!NROW(lines)) {
    return(character())
  }

  hit_counts <- ifelse(
    lines$coverage == "",
    "",
    ifelse(lines$coverage == "0", "!", paste0(lines$coverage, "x"))
  )
  if (!is.null(lines$total)) {
    has_branches <- !is.na(lines$total)
    hit_counts[has_branches] <- paste(
      hit_counts[has_branches],
      lines$branch_details[has_branches],
      sep = ifelse(hit_counts[has_branches] == "", "", "; ")
    )
  }

  missed <- lines$coverage == "0"
  line_numbers <- as.character(lines$line)
  line_numbers[missed] <- paste0("**", line_numbers[missed], "**")
  hit_counts <- markdown_escape(hit_counts)
  hit_counts[missed] <- paste0("**", hit_counts[missed], "**")
  source <- vapply(
    seq_along(lines$source),
    function(i) {
      markdown_source_cell(lines$source[[i]], bold = missed[[i]])
    },
    character(1),
    USE.NAMES = FALSE
  )
  rows <- paste0(
    "| ",
    line_numbers,
    " | ",
    hit_counts,
    " | ",
    source,
    " |"
  )
  c(
    "| Line | Coverage | Source |",
    "| ---: | :--- | :--- |",
    rows
  )
}

# Format one source line as a Markdown table cell without breaking the table.
markdown_source_cell <- function(x, bold = FALSE) {
  if (!nzchar(x)) {
    return("")
  }
  comment <- grepl("^[[:space:]]*#", x)
  # Escape table delimiters so pipes stay inside the inline code span.
  x <- gsub("|", paste0("\\", "|"), x, fixed = TRUE)
  source <- markdown_code_span(x)

  if (comment && bold) {
    source <- paste0("***", source, "***")
  } else if (comment) {
    source <- paste0("*", source, "*")
  } else if (bold) {
    source <- paste0("**", source, "**")
  }
  source
}

# Wrap text in a code span using a delimiter absent from the text.
markdown_code_span <- function(x) {
  if (!nzchar(x)) {
    return("")
  }
  backticks <- gregexpr("`+", x, perl = TRUE)
  runs <- unlist(regmatches(x, backticks), use.names = FALSE)
  fence <- strrep("`", if (length(runs)) max(nchar(runs)) + 1L else 1L)
  paste0(fence, x, fence)
}