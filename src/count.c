#include <R.h>
#include <Rinternals.h>
#include <stdint.h>
#include <stdlib.h>

/* The counts of the traces are held here, in the order their keys were added,
 * and instrumented code passes the key of its trace to `covr_count()`. R keeps
 * a single `CHARSXP` for each string, so keys are looked up by the address of
 * their `CHARSXP` in a hash table. The code can be serialized, e.g. in the
 * lazy-load database of an instrumented package or sent to another process.
 * Keys that are not added to the process, e.g. because a function was sent to
 * another process, are ignored. A key keeps its count for the life of the
 * process, also after `clear_counters()`.
 *
 * The counts of instrumented base R (see `instrument_base_r()`), whose keys are
 * added by `covr_count_auto()`, are taken and reset apart from those of
 * packages, as a process can count both and each saves its own. */
static double *counts = NULL;
static unsigned char *is_base = NULL; // whether each key is of base R
static SEXP keys = NULL; // a preserved STRSXP, for reading the counts back
static int n_keys = 0;
static int capacity = 0;

// An open addressing table of the keys' `CHARSXP` addresses to their index + 1.
static SEXP *table_keys = NULL;
static int *table_index = NULL;
static size_t table_size = 0; // a power of two, at least twice n_keys

static size_t slot_of(SEXP x, size_t mask) {
  uint64_t h = ((uint64_t)(uintptr_t)x >> 4) * 0x9E3779B97F4A7C15ull;
  return (size_t)(h >> 20) & mask;
}

// The index of the key `x`, or -1.
static int find(SEXP x) {
  if (table_size == 0) {
    return -1;
  }
  size_t mask = table_size - 1;
  for (size_t i = slot_of(x, mask);; i = (i + 1) & mask) {
    if (table_keys[i] == x) {
      return table_index[i] - 1;
    }
    if (table_keys[i] == NULL) {
      return -1;
    }
  }
}

static void insert(SEXP x, int index) {
  size_t mask = table_size - 1;
  size_t i = slot_of(x, mask);
  while (table_keys[i] != NULL) {
    i = (i + 1) & mask;
  }
  table_keys[i] = x;
  table_index[i] = index + 1;
}

// Grow the counts, keys and table. R allocations can longjmp, so they are
// done before the raw allocations, and a failure of those releases the new
// keys, leaving the state as it was.
static void grow(void) {
  int new_capacity = capacity == 0 ? 4096 : capacity * 2;
  size_t new_size = (size_t)new_capacity * 2;

  SEXP new_keys = PROTECT(Rf_allocVector(STRSXP, new_capacity));
  for (int i = 0; i < n_keys; ++i) {
    SET_STRING_ELT(new_keys, i, STRING_ELT(keys, i));
  }
  R_PreserveObject(new_keys);
  UNPROTECT(1);

  SEXP *new_table_keys = (SEXP *)calloc(new_size, sizeof(SEXP));
  int *new_table_index = (int *)calloc(new_size, sizeof(int));
  unsigned char *new_is_base =
      (unsigned char *)realloc(is_base, (size_t)new_capacity);
  if (new_is_base != NULL) {
    is_base = new_is_base;
  }
  double *new_counts =
      (double *)realloc(counts, (size_t)new_capacity * sizeof(double));
  if (new_table_keys == NULL || new_table_index == NULL || // # nocov start
      new_counts == NULL || new_is_base == NULL) {
    free(new_table_keys);
    free(new_table_index);
    // `counts` is still valid if only another allocation failed
    if (new_counts != NULL) {
      counts = new_counts;
    }
    R_ReleaseObject(new_keys);
    Rf_error("can't allocate memory for the counts");
  } // # nocov end
  counts = new_counts;

  if (keys != NULL) {
    R_ReleaseObject(keys);
  }
  keys = new_keys;
  free(table_keys);
  free(table_index);
  table_keys = new_table_keys;
  table_index = new_table_index;
  table_size = new_size;
  capacity = new_capacity;
  for (int i = 0; i < n_keys; ++i) {
    insert(STRING_ELT(keys, i), i);
  }
}

// `Rf_charIsASCII()` is only in R's API since R 4.5.0.
static int is_ascii(SEXP x) {
  for (const unsigned char *s = (const unsigned char *)CHAR(x); *s; ++s) {
    if (*s > 127) {
      return 0;
    }
  }
  return 1;
}

static SEXP utf8_key(SEXP x) {
  return Rf_mkCharCE(Rf_translateCharUTF8(x), CE_UTF8);
}

static void add_key(SEXP x, int base) {
  if (find(x) >= 0) {
    return;
  }
  // Strings of the other encoding are found by their UTF-8 form, see
  // `covr_count()`.
  if (!is_ascii(x) && Rf_getCharCE(x) != CE_UTF8) {
    x = utf8_key(x);
    if (find(x) >= 0) {
      return;
    }
  }
  if (n_keys == capacity) {
    PROTECT(x);
    grow();
    UNPROTECT(1);
  }
  SET_STRING_ELT(keys, n_keys, x);
  counts[n_keys] = 0;
  is_base[n_keys] = (unsigned char)base;
  insert(x, n_keys);
  ++n_keys;
}

// Add a count for each of the strings `keys` that has none yet.
SEXP covr_counter_add(SEXP keys_) {
  R_xlen_t n = XLENGTH(keys_);
  for (R_xlen_t i = 0; i < n; ++i) {
    add_key(STRING_ELT(keys_, i), 0);
  }
  return R_NilValue;
}

static void count_key(SEXP x) {
  int i = find(x);
  if (i >= 0) {
    counts[i]++;
  } else if (!is_ascii(x)) {
    // The same string with another encoding is another `CHARSXP`.
    SEXP u = PROTECT(utf8_key(x));
    i = find(u);
    if (i >= 0) {
      counts[i]++;
    }
    UNPROTECT(1);
  }
}

// Called by instrumented code for every evaluated expression.
SEXP covr_count(SEXP key) {
  count_key(STRING_ELT(key, 0));
  return R_NilValue;
}

// `covr:::branch_index()` and `covr:::switch_misses()`, set when covr is
// loaded, for the conditions and `EXPR`s that aren't plain values.
static SEXP branch_index_fun = NULL;
static SEXP switch_misses_fun = NULL;

// `fun` is `NULL` when covr is unloaded, so the closures (and covr's namespace)
// aren't kept alive.
static void set_fun(SEXP *slot, SEXP fun) {
  if (*slot != NULL) {
    R_ReleaseObject(*slot);
    *slot = NULL;
  }
  if (fun != R_NilValue) {
    R_PreserveObject(fun);
    *slot = fun;
  }
}

SEXP covr_set_fallbacks(SEXP branch_index, SEXP switch_misses) {
  set_fun(&branch_index_fun, branch_index);
  set_fun(&switch_misses_fun, switch_misses);
  return R_NilValue;
}

// `fun(quote(x), ...)`: `x` is quoted, as it can be a symbol or a call.
static SEXP call_quoted(SEXP fun, SEXP x, SEXP extra) {
  SEXP quoted = PROTECT(Rf_lang2(Rf_install("quote"), x));
  SEXP call = PROTECT(extra == NULL ? Rf_lang2(fun, quoted)
                                    : Rf_lang3(fun, quoted, extra));
  SEXP res = Rf_eval(call, R_BaseEnv);
  UNPROTECT(2);
  return res;
}

// Called by instrumented code for the condition `cond` of every `if` and
// `while`: counts `keys[1]` if it is true and `keys[2]` if it is false, and
// returns it unchanged, so `if` signals its own errors and warnings. Plain
// logical and numeric scalars are counted here, a number being true if it isn't
// zero, and nothing being counted for `NA`, which `if` rejects. Other
// conditions, including objects, e.g. factors, which `if` treats apart, are
// left to `branch_index()`.
SEXP covr_branch(SEXP keys, SEXP cond) {
  int i = NA_INTEGER;
  int plain = Rf_isVectorAtomic(cond) && !Rf_isObject(cond) && XLENGTH(cond) == 1;
  if (plain && TYPEOF(cond) == LGLSXP) {
    int v = LOGICAL_ELT(cond, 0);
    i = v == NA_LOGICAL ? NA_INTEGER : (v ? 0 : 1);
  } else if (plain && TYPEOF(cond) == INTSXP) {
    int v = INTEGER_ELT(cond, 0);
    i = v == NA_INTEGER ? NA_INTEGER : (v != 0 ? 0 : 1);
  } else if (plain && TYPEOF(cond) == REALSXP) {
    double d = REAL_ELT(cond, 0);
    i = ISNAN(d) ? NA_INTEGER : (d != 0 ? 0 : 1);
  } else if (branch_index_fun != NULL) {
    SEXP res = PROTECT(call_quoted(branch_index_fun, cond, NULL));
    if (TYPEOF(res) == INTSXP && XLENGTH(res) == 1 &&
        INTEGER(res)[0] != NA_INTEGER) {
      i = INTEGER(res)[0] - 1;
    }
    UNPROTECT(1);
  }
  if (i != NA_INTEGER) {
    count_key(STRING_ELT(keys, i));
  }
  return cond;
}

// Called by instrumented code for the `EXPR` of every `switch()` with `n` arms
// and an added default: counts `arm`, its "no match" branch, if a number
// selects no arm, and returns `expr` unchanged. A number selects the arm
// `as.integer(expr)` if it is from 1 to `n + 1`, where `n + 1` is the added
// default, which counts itself. Other `EXPR`s, except strings, which the
// added default catches, are left to `switch_misses()`.
SEXP covr_switch(SEXP arm, SEXP expr, SEXP n_) {
  int n = Rf_asInteger(n_);
  int miss = 0;
  int plain = Rf_isVectorAtomic(expr) && !Rf_isObject(expr) && XLENGTH(expr) == 1;
  if (plain && (TYPEOF(expr) == INTSXP || TYPEOF(expr) == LGLSXP)) {
    int v = TYPEOF(expr) == INTSXP ? INTEGER_ELT(expr, 0)
                                          : LOGICAL_ELT(expr, 0);
    miss = v == NA_INTEGER || v < 1 || v > n + 1;
  } else if (plain && TYPEOF(expr) == REALSXP) {
    double d = REAL_ELT(expr, 0);
    miss = ISNAN(d) || d < 1 || d >= n + 2;
  } else if (TYPEOF(expr) != STRSXP && switch_misses_fun != NULL) {
    SEXP res = PROTECT(call_quoted(switch_misses_fun, expr, n_));
    miss = Rf_asLogical(res) == TRUE;
    UNPROTECT(1);
  }
  if (miss) {
    count_key(STRING_ELT(arm, 0));
  }
  return expr;
}

// Like `covr_count()`, but a key that has no count yet gets one, so a process
// doesn't need to register the keys of all the traces in the code it runs
// before it can count them. Used by the instrumented code of base R (see
// `instrument_base_r()`), which has hundreds of thousands of them.
SEXP covr_count_auto(SEXP key) {
  SEXP x = STRING_ELT(key, 0);
  int i = find(x);
  if (i < 0) {
    add_key(x, 1);
    i = find(x);
    if (i < 0) {
      // The key was added as its UTF-8 form
      SEXP u = PROTECT(utf8_key(x));
      i = find(u);
      UNPROTECT(1);
    }
  }
  if (i >= 0) {
    counts[i]++;
  }
  return R_NilValue;
}

// A named numeric vector of the non-zero counts (named by key), which are
// reset: those of base R if `base` is `TRUE`, or of packages otherwise.
SEXP covr_counter_take(SEXP base) {
  unsigned char b = (unsigned char)Rf_asLogical(base);
  int n = 0;
  for (int i = 0; i < n_keys; ++i) {
    if (counts[i] != 0 && is_base[i] == b) {
      ++n;
    }
  }
  SEXP res = PROTECT(Rf_allocVector(REALSXP, n));
  SEXP nms = PROTECT(Rf_allocVector(STRSXP, n));
  for (int i = 0, j = 0; i < n_keys; ++i) {
    if (counts[i] != 0 && is_base[i] == b) {
      REAL(res)[j] = counts[i];
      SET_STRING_ELT(nms, j, STRING_ELT(keys, i));
      counts[i] = 0;
      ++j;
    }
  }
  Rf_setAttrib(res, R_NamesSymbol, nms);
  UNPROTECT(2);
  return res;
}

// Discard the counts of base R if `base` is `TRUE`, or of packages otherwise,
// keeping the keys.
SEXP covr_counter_reset(SEXP base) {
  unsigned char b = (unsigned char)Rf_asLogical(base);
  for (int i = 0; i < n_keys; ++i) {
    if (is_base[i] == b) {
      counts[i] = 0;
    }
  }
  return R_NilValue;
}
