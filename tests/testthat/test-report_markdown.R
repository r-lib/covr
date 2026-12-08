test_that("report_markdown() writes a linked report with annotated source", {
  dir <- withr::local_tempdir()
  withr::local_dir(dir)
  writeLines(
    c(
      "# source comment",
      "f <- function(key) {",
      "  if (is.null(key) || !nzchar(key)) {",
      "    stop('missing key')",
      "  }",
      "  1",
      "}",
      "g <- function() 2"
    ),
    "source.R"
  )
  writeLines("f('key')", "test.R")
  cov <- file_coverage("source.R", "test.R")
  output <- report_markdown(cov, file.path("nested", "report.md"))
  report <- paste(readLines(output), collapse = "\n")

  expect_equal(
    output,
    file.path(normalizePath(file.path(dir, "nested")), "report.md")
  )
  expect_match(
    report,
    paste0("# Coverage - ", sprintf("%02.2f%%", percent_coverage(cov))),
    fixed = TRUE
  )
  expect_match(report, "[`source.R`](#sourcer)", fixed = TRUE)
  expect_match(report, "## `source.R`", fixed = TRUE)
  expect_match(
    report,
    "| File | Lines | Relevant | Covered | Missed | Hits/line | Coverage |",
    fixed = TRUE
  )
  expect_match(report, "*`# source comment`*", fixed = TRUE)
  expect_match(report, "if (is.null(key) \\|\\| !nzchar(key))", fixed = TRUE)
  expect_match(report, "**!**", fixed = TRUE)
})

test_that("report_markdown() includes branch coverage", {
  cov <- branch_coverage(report_fixture, report_fixture_tests)
  output <- report_markdown(cov, withr::local_tempfile(fileext = ".md"))
  report <- paste(readLines(output), collapse = "\n")

  expect_match(
    report,
    "# Coverage - 57.14% (branches 66.67%)",
    fixed = TRUE
  )
  expect_match(report, "| Branches |", fixed = TRUE)
  expect_match(report, "branches 1/2", fixed = TRUE)
})
