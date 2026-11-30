## Minor release

This release adds new features (measuring the coverage of several packages
together, of installed packages run by other tools, and of base R) and fixes
the problems in CRAN's checks of covr 4.0.0, which need fixing before
2026-12-07:

* The test failure in `test-trace_tests.R` on r-devel-linux-x86_64-fedora-gcc,
  the macOS flavors and M1mac. covr took every file under the first library
  as a test, which with `_R_CHECK_SUGGESTS_ONLY_=false` includes all of
  covr's own tests in `covr.Rcheck/tests`.
* The NOTE about the non-API entry points `PRVALUE` and `Rf_findVarInFrame3`
  on the r-oldrel flavors. They are no longer used.

## R CMD check results

0 errors | 0 warnings | 0 notes

## Reverse dependencies

We checked the 12 packages that depend on, import or link to covr (10 on CRAN
and 2 on Bioconductor), comparing R CMD check results with the CRAN and the
development version of covr.

* We saw 0 new problems.
* We failed to check 0 packages.
