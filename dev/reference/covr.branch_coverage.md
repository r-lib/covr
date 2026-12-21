# Branch coverage

By setting `options(covr.branch_coverage = TRUE)` before measuring
coverage, covr also records which branches of each *decision* in R code
were taken. The decisions are `if`,
[`switch()`](https://rdrr.io/r/base/switch.html), `for` and `while`,
each with two or more branches. Line and expression coverage are the
same as without it. Branch coverage is experimental: what counts as a
branch, and how branches are stored and reported, may change.

## Details

The option is read when the code is instrumented, so it has no cost when
it is not set. When it is set, every decision that runs also counts its
branches, which makes the code slower.

## Branches

- An `if` has two branches, `"TRUE"` and `"FALSE"`. The `"FALSE"` branch
  of an `if` without an `else` is taken when the condition is `FALSE`.
  Nothing is recorded if the condition is `NA` or otherwise signals an
  error.

- A [`switch()`](https://rdrr.io/r/base/switch.html) has a branch for
  each of its arms, labelled with the name of the arm. Arms that fall
  through to the next arm (`switch(x, a = , b = 1)`) share its branch,
  labelled `"a, b"`. An unnamed arm is labelled `"<default>"`, or with
  its position if all arms are unnamed. A
  [`switch()`](https://rdrr.io/r/base/switch.html) without a default arm
  has another branch, `"<no match>"`, taken when no arm matches,
  including a number that selects no arm. A
  [`switch()`](https://rdrr.io/r/base/switch.html) with `...` as its
  selector or as an arm, or with an argument spliced with rlang's `!!!`,
  has no branches.

- A `for` or `while` loop has two branches, `"body"`, taken each time
  the loop runs its body, and `"exit"`, taken when the loop finishes: a
  `for` loop at the end of its sequence, and a `while` loop when its
  condition is `FALSE`. Leaving a loop with
  [`break`](https://rdrr.io/r/base/Control.html),
  [`return()`](https://rdrr.io/r/base/function.html) or an error doesn't
  take `"exit"`. As most `for` loops run to the end of their sequence,
  the `"body"` branch usually tells more: it is missed by a loop whose
  body never ran. For a `for` loop,
  [`break`](https://rdrr.io/r/base/Control.html) is only recognised
  where it is written in the loop itself, or in the arguments of `{`,
  `(`, `if`, [`switch()`](https://rdrr.io/r/base/switch.html), `&&`,
  `||`, assignments, [`try()`](https://rdrr.io/r/base/try.html),
  [`tryCatch()`](https://rdrr.io/r/base/conditions.html),
  [`withCallingHandlers()`](https://rdrr.io/r/base/conditions.html),
  [`suppressWarnings()`](https://rdrr.io/r/base/warning.html),
  [`suppressMessages()`](https://rdrr.io/r/base/message.html),
  [`invisible()`](https://rdrr.io/r/base/invisible.html),
  [`identity()`](https://rdrr.io/r/base/identity.html) and
  `withr::with_*()`, or inside `.()` in
  [`bquote()`](https://rdrr.io/r/base/bquote.html) without `where` (also
  `..()` with `splice = TRUE`). A
  [`break`](https://rdrr.io/r/base/Control.html) in an argument of any
  other call, e.g. in `eval(quote(break))`, isn't seen, so `"exit"` can
  overcount there. An error while a `for` loop is left with
  [`break`](https://rdrr.io/r/base/Control.html), or a
  [`next`](https://rdrr.io/r/base/Control.html) or
  [`break`](https://rdrr.io/r/base/Control.html) in the `finally` of
  [`tryCatch()`](https://rdrr.io/r/base/conditions.html), can make
  `"exit"` undercount.

`&&`, `||`, `repeat` and `while (TRUE)` loops have no branches, nor does
compiled code.

If the line where a decision starts is excluded, e.g. with `# nocov`
(see [exclusions](https://covr.r-lib.org/dev/reference/exclusions.md)),
all its branches are excluded too.

## Results

The branches are in the `branches` attribute of the coverage object, a
list with an element for each decision, named like the elements of the
coverage object (see
[coverage](https://covr.r-lib.org/dev/reference/coverage.md)). Each is a
list with the `srcref` of the decision, its `functions`, the `labels` of
its branches, and `value`, the number of times each branch was taken.
Use `tally_coverage(by = "branch")` for a data frame with one row for
each branch, and `percent_coverage(by = "branch")` for the percentage of
branches taken.

[`report()`](https://covr.r-lib.org/dev/reference/report.md),
[`file_report()`](https://covr.r-lib.org/dev/reference/file_report.md),
[`lcov()`](https://covr.r-lib.org/dev/reference/lcov.md),
[`cobertura()`](https://covr.r-lib.org/dev/reference/cobertura.md),
[`sonarqube()`](https://covr.r-lib.org/dev/reference/sonarqube.md),
[`codecov()`](https://covr.r-lib.org/dev/reference/codecov.md) and
[`coveralls()`](https://covr.r-lib.org/dev/reference/coveralls.md)
include the branches. The reports show the number of branches taken on
each line and the percentage of branches taken in each file, and show a
line with branches that weren't all taken as partly covered. Codecov
shows such lines as partly covered too, and counts them as not covered
in the coverage percentage, so the percentage on Codecov is lower with
branch coverage.

## Examples

``` r
withr::with_options(list(covr.branch_coverage = TRUE), {
  cov <- code_coverage(
    "f <- function(x) {\n  if (x > 0) 'positive'\n  'done'\n}",
    "f(1)"
  )
})
tally_coverage(cov, by = "branch")
#>                               filename functions line column branch label value
#> 1 /tmp/RtmpnvDHtQ/source.R191710455ecd         f    2      3      1  TRUE     1
#> 2 /tmp/RtmpnvDHtQ/source.R191710455ecd         f    2      3      2 FALSE     0
percent_coverage(cov, by = "branch")
#> [1] 50
```
