#define USE_RINTERNALS
#include <R.h>
#include <Rversion.h>
#include <Rinternals.h>
#include <R_ext/Error.h>
#include <R_ext/Rdynload.h>
#include <Rdefines.h>
#include <stdlib.h>  // for NULL
#include <stdint.h> // for uint64_t
#include <string.h> // for memcmp


inline static
void CheckBody(SEXP x) {
  switch (TYPEOF(x)) {
  case NILSXP:
  case SYMSXP:
  case LISTSXP:
  // case CLOSXP:
  case ENVSXP:
  case PROMSXP:
  case LANGSXP:
  // case SPECIALSXP:
  // case BUILTINSXP:
  case CHARSXP:
  case LGLSXP:
  case INTSXP:
  case REALSXP:
  case CPLXSXP:
  case STRSXP:
  // case DOTSXP:
  // case ANYSXP:
  case VECSXP:
  case EXPRSXP:
  case BCODESXP:
  case EXTPTRSXP:
  case WEAKREFSXP:
  case RAWSXP:
  case S4SXP: // renamed to OBJSXP
    return;

  default: // # nocov start
    error("Unexpected closure body type"); // # nocov end
  }
}

inline static
void CheckEnvironment(SEXP x) {
  if(TYPEOF(x) != ENVSXP)
    error("Unexpected closure env type"); // # nocov
}

inline static
void CheckFormals(SEXP ls) {
  // copied from R:
  // https://github.com/wch/r-source/blob/tags/R-4-4-2/src/main/eval.c#L3842-L3852
  if (isList(ls)) {
    for (; ls != R_NilValue; ls = CDR(ls))
      if (TYPEOF(TAG(ls)) != SYMSXP)
        goto err; // # nocov
    return;
  }
  err: // # nocov start
    error("Unexpected closure formals"); // # nocov end
}

SEXP covr_reassign_function(SEXP old_fun, SEXP new_fun) {
  if (TYPEOF(old_fun) != CLOSXP) error("old_fun must be a function");
  if (TYPEOF(new_fun) != CLOSXP) error("new_fun must be a function");
  if (old_fun == new_fun) return R_NilValue;

  // The goal is to modify `old_fun` in place, so that all existing references
  // to `old_fun` call the tracing `new_fun` instead.
  // Newer R versions no longer expose the closure setters. We copy the fields
  // manually below, but first trigger R's write barrier through its attribute
  // API so an old closure can safely reference the replacement's younger fields.
  // Rather than using memcpy() with a hard-coded byte offset, we mirror the R
  // internals SEXPREC struct defs here, to hopefully match the alignment
  // behavior of R (e.g., on windows).

  // Mirror the exact structures of SEXPREC from R internals
  struct proxy_sxpinfo_struct {
    uint64_t bits;  // guaranteed to be 64 bits
  };

  struct proxy_closxp_struct {
    struct SEXPREC *formals;
    struct SEXPREC *body;
    struct SEXPREC *env;
  };

  struct proxy_sexprec {
    struct proxy_sxpinfo_struct sxpinfo;
    struct SEXPREC *attrib;
    struct SEXPREC *gengc_next_node, *gengc_prev_node;
    union {
      struct proxy_closxp_struct closxp;
      // We could add other union members if needed
    } u;
  };

  typedef struct proxy_sexprec* proxy_sexp;

  proxy_sexp old = (proxy_sexp) old_fun;
  proxy_sexp new = (proxy_sexp) new_fun;

  // Sanity checks. If the closxp struct is not what we expect, then the
  // underlying internal memory layout of a CLOSXP has probably changed and we
  // need to update this code.
  // https://github.com/wch/r-source/blob/tags/R-4-4-2/src/include/Defn.h#L170-L174
  CheckFormals(old->u.closxp.formals);
  CheckFormals(new->u.closxp.formals);
  CheckBody(old->u.closxp.body);
  CheckBody(new->u.closxp.body);
  CheckEnvironment(old->u.closxp.env);
  CheckEnvironment(new->u.closxp.env);

  MARK_NOT_MUTABLE(old_fun);
  MARK_NOT_MUTABLE(old->u.closxp.body);
  MARK_NOT_MUTABLE(old->u.closxp.env);
  MARK_NOT_MUTABLE(old->u.closxp.formals);

  MARK_NOT_MUTABLE(new_fun);
  MARK_NOT_MUTABLE(new->u.closxp.body);
  MARK_NOT_MUTABLE(new->u.closxp.env);
  MARK_NOT_MUTABLE(new->u.closxp.formals);

  // A raw field copy bypasses R's generational-GC write barrier. Install a
  // temporary attribute pointing to new_fun through the barrier-aware API.
  // The copy must be shallow so it references the exact incoming closure.
  SEXP anchor = PROTECT(Rf_allocVector(VECSXP, 0));
  Rf_setAttrib(anchor, Rf_install("covr_gc_anchor"), new_fun);
  SHALLOW_DUPLICATE_ATTRIB(old_fun, anchor);

  // R now either remembers old_fun for scanning or has aged the incoming
  // reference graph. Removing the attribute does not undo that bookkeeping.
  old->u.closxp = new->u.closxp;

  // Restore the replacement's attributes and object/S4 flags, removing the
  // temporary anchor. No permanent GC roots or extra user-visible attributes
  // remain after reassignment.
  DUPLICATE_ATTRIB(old_fun, new_fun);
  UNPROTECT(1);

  return R_NilValue;
}


SEXP covr_duplicate_(SEXP x) { return duplicate(x); }

// The address of an object, used to track objects by identity.
SEXP covr_address(SEXP x) {
  char buf[64];
  snprintf(buf, sizeof(buf), "%p", (void *)x);
  return mkString(buf);
}

// Whether `name` in `env` is a promise that has not been evaluated yet, checked
// without forcing it, or NULL if that can't be told: before R 4.6 there is no
// API to inspect a binding, and `is_unforced_promise()` falls back to R code.
SEXP covr_is_unforced_promise(SEXP env, SEXP name) {
#if R_VERSION >= R_Version(4, 6, 0)
  SEXP sym = installChar(STRING_ELT(name, 0));
  return ScalarLogical(R_GetBindingType(sym, env) == R_BindingTypeDelayed);
#else
  return R_NilValue;
#endif
}

// A weak reference to the environment `x`, which doesn't keep `x` from being
// garbage collected.
SEXP covr_weakref(SEXP x) {
  return R_MakeWeakRef(x, R_NilValue, R_NilValue, FALSE);
}

// The environment referenced by `ref`, or `NULL` if it was garbage collected.
SEXP covr_weakref_key(SEXP ref) { return R_WeakRefKey(ref); }

#if R_VERSION < R_Version(4, 5, 0)
#define R_ClosureFormals(x) FORMALS(x)
#define R_ClosureBody(x) BODY(x)
#define R_ClosureEnv(x) CLOENV(x)
#define ANY_ATTRIB(x) (ATTRIB(x) != R_NilValue)

// Backport from "Writing R Extensions"
static SEXP R_mkClosure(SEXP formals, SEXP body, SEXP env) {
  SEXP fun = Rf_allocSExp(CLOSXP);
  SET_FORMALS(fun, formals);
  SET_BODY(fun, body);
  SET_CLOENV(fun, env);
  return fun;
}
#endif

#if R_VERSION < R_Version(4, 6, 0)
// Backport from "Writing R Extensions"
static SEXP R_mapAttrib(SEXP x, SEXP (*FUN)(SEXP, SEXP, void *), void *data) {
  PROTECT_INDEX api;
  SEXP a = ATTRIB(x);
  SEXP val = NULL;

  PROTECT_WITH_INDEX(a, &api);
  while (a != R_NilValue) {
    SEXP tag = PROTECT(TAG(a));
    SEXP attr = PROTECT(CAR(a));
    val = FUN(tag, attr, data);
    UNPROTECT(2);
    if (val != NULL) break;
    REPROTECT(a = CDR(a), api);
  }
  UNPROTECT(1);
  return val;
}
#endif

// Before R 4.2, defining USE_RINTERNALS makes `R_CheckStack()` a macro using
// variables that aren't in the headers; use the function.
#undef R_CheckStack

static SEXP srcref_sym, srcfile_sym, whole_srcref_sym;

// Source references are kept, as their `srcfile` environment is needed to
// report the test.
static Rboolean is_srcref_tag(SEXP tag) {
  return tag == srcref_sym || tag == srcfile_sym || tag == whole_srcref_sym;
}

// Whether the attributes of objects of this type can be stripped. Others, e.g.
// external pointers, aren't copied by `shallow_duplicate()`, so setting their
// attributes would modify the original.
static Rboolean has_strippable_attrib(SEXP x) {
  switch (TYPEOF(x)) {
  case LGLSXP:
  case INTSXP:
  case REALSXP:
  case CPLXSXP:
  case STRSXP:
  case RAWSXP:
  case VECSXP:
  case EXPRSXP:
  case LANGSXP:
  case LISTSXP:
  case CLOSXP:
  case S4SXP:
    return TRUE;
  default:
    return FALSE;
  }
}

// Whether `x` can hold an environment, which is checked before recursing as
// lists can have many elements.
static inline Rboolean may_hold_env(SEXP x) {
  if (TYPEOF(x) == ENVSXP) return TRUE;
  if (!has_strippable_attrib(x)) return FALSE;
  // atomic vectors can only hold environments in their attributes
  return !isVectorAtomic(x) || ANY_ATTRIB(x);
}

static SEXP strip_envs(SEXP x);

typedef struct {
  SEXP changes;
  PROTECT_INDEX ipx;
} attr_changes;

static SEXP strip_attr(SEXP tag, SEXP value, void *data) {
  if (is_srcref_tag(tag)) return NULL;
  SEXP stripped = strip_envs(value);
  if (stripped != value) {
    attr_changes *d = data;
    PROTECT(stripped);
    REPROTECT(d->changes = CONS(stripped, d->changes), d->ipx);
    SET_TAG(d->changes, tag);
    UNPROTECT(1);
  }
  return NULL;
}

// `x` with the environments it holds replaced with the empty environment, or
// `x` itself if it holds none. Environments are replaced wherever they are in
// the elements of calls, pairlists and lists, and in attributes; functions get
// the empty environment, but their formals and bodies are kept as they are.
// Parts are copied only if something in them changes, and no methods are
// dispatched.
static SEXP strip_envs(SEXP x) {
  R_CheckStack();
  int type = TYPEOF(x);
  if (type == ENVSXP) return R_EmptyEnv;
  if (!may_hold_env(x)) return x;

  PROTECT_INDEX ipx;
  SEXP out = x;
  PROTECT_WITH_INDEX(out, &ipx);

  switch (type) {
  case LANGSXP:
  case LISTSXP: {
    R_xlen_t i = 0;
    SEXP out_node = R_NilValue;
    for (SEXP node = x; node != R_NilValue; node = CDR(node), i++) {
      SEXP elt = CAR(node);
      SEXP stripped = may_hold_env(elt) ? strip_envs(elt) : elt;
      if (stripped != elt) {
        PROTECT(stripped);
        if (out == x) {
          REPROTECT(out = shallow_duplicate(x), ipx);
          out_node = out;
          for (R_xlen_t j = 0; j < i; j++) out_node = CDR(out_node);
        }
        SETCAR(out_node, stripped);
        UNPROTECT(1);
      }
      if (out != x) out_node = CDR(out_node);
    }
    break;
  }
  case VECSXP:
  case EXPRSXP:
    for (R_xlen_t i = 0, n = XLENGTH(x); i < n; i++) {
      SEXP elt = VECTOR_ELT(x, i);
      if (!may_hold_env(elt)) continue;
      SEXP stripped = strip_envs(elt);
      if (stripped != elt) {
        PROTECT(stripped);
        if (out == x) REPROTECT(out = shallow_duplicate(x), ipx);
        SET_VECTOR_ELT(out, i, stripped);
        UNPROTECT(1);
      }
    }
    break;
  default:
    break;
  }

  attr_changes d = {R_NilValue, 0};
  PROTECT_WITH_INDEX(d.changes, &d.ipx);
  R_mapAttrib(x, strip_attr, &d);

  if (type == CLOSXP) {
    if (R_ClosureEnv(x) != R_EmptyEnv || d.changes != R_NilValue) {
      REPROTECT(out = R_mkClosure(R_ClosureFormals(x), R_ClosureBody(x),
                                  R_EmptyEnv),
                ipx);
      SHALLOW_DUPLICATE_ATTRIB(out, x);
    }
  } else if (d.changes != R_NilValue && out == x) {
    REPROTECT(out = shallow_duplicate(x), ipx);
  }
  // `Rf_setAttrib()` checks attributes such as `comment` and `names`, which
  // the slots of S4 objects needn't satisfy; these can't hold environments in
  // other objects.
  Rboolean s4 = isS4(x);
  for (SEXP c = d.changes; c != R_NilValue; c = CDR(c)) {
    if (s4) {
      REPROTECT(out = R_do_slot_assign(out, TAG(c), CAR(c)), ipx);
    } else {
      Rf_setAttrib(out, TAG(c), CAR(c));
    }
  }

  UNPROTECT(2);
  return out;
}

SEXP covr_strip_envs(SEXP x) { return strip_envs(x); }

static Rboolean same_ignoring_envs(SEXP stripped, SEXP x);

typedef struct {
  SEXP stripped;
  int n;
  // `identical()` ignores the source references of functions
  Rboolean skip_srcref;
} attr_compare;

static SEXP count_attr(SEXP tag, SEXP value, void *data) {
  attr_compare *d = data;
  if (!(d->skip_srcref && tag == srcref_sym)) d->n++;
  return NULL;
}

static SEXP find_attr(SEXP tag, SEXP value, void *data) {
  return tag == *(SEXP *)data ? value : NULL;
}

static SEXP compare_attr(SEXP tag, SEXP value, void *data) {
  attr_compare *d = data;
  if (d->skip_srcref && tag == srcref_sym) return NULL;
  d->n--;
  // the attribute itself rather than `Rf_getAttrib()`, which expands compact
  // row names
  SEXP other = R_mapAttrib(d->stripped, find_attr, &tag);
  if (other == NULL) return value;
  PROTECT(other);
  Rboolean same = is_srcref_tag(tag) ? R_compute_identical(other, value, 16)
                                     : same_ignoring_envs(other, value);
  UNPROTECT(1);
  // any non-NULL value stops the iteration
  return same ? NULL : value;
}

static Rboolean same_attrib(SEXP stripped, SEXP x) {
  attr_compare d = {stripped, 0, TYPEOF(x) == CLOSXP};
  R_mapAttrib(stripped, count_attr, &d);
  if (R_mapAttrib(x, compare_attr, &d) != NULL) return FALSE;
  return d.n == 0;
}

// Doubles are equal as in `identical()`: NA only equals NA, NaN equals NaN,
// and 0 equals -0.
static Rboolean same_double(double a, double b) {
  if (R_IsNA(a) || R_IsNA(b)) return R_IsNA(a) && R_IsNA(b);
  if (ISNAN(a) || ISNAN(b)) return ISNAN(a) && ISNAN(b);
  return a == b;
}

#define REGION_SIZE 512

// Whether the elements of the atomic vectors `a` and `b`, of the same type and
// length, are identical. Vectors without a data pointer, such as compact ALTREP
// sequences, are read in chunks, so they aren't expanded.
static Rboolean same_atomic_elements(SEXP a, SEXP b) {
  R_xlen_t n = XLENGTH(a);
  const void *data_a = TYPEOF(a) == STRSXP ? NULL : DATAPTR_OR_NULL(a);
  const void *data_b = TYPEOF(b) == STRSXP ? NULL : DATAPTR_OR_NULL(b);
  if (data_a != NULL && data_b != NULL) {
    // e.g. ALTREP wrappers of the same vector
    if (data_a == data_b) return TRUE;
    switch (TYPEOF(a)) {
    case LGLSXP:
    case INTSXP:
      return memcmp(data_a, data_b, n * sizeof(int)) == 0;
    case RAWSXP:
      return memcmp(data_a, data_b, n) == 0;
    case REALSXP: {
      const double *pa = data_a, *pb = data_b;
      for (R_xlen_t i = 0; i < n; i++) {
        if (!same_double(pa[i], pb[i])) return FALSE;
      }
      return TRUE;
    }
    default:
      break;
    }
  }
  switch (TYPEOF(a)) {
  case LGLSXP:
  case INTSXP: {
    int buf_a[REGION_SIZE], buf_b[REGION_SIZE];
    for (R_xlen_t i = 0; i < n; i += REGION_SIZE) {
      R_xlen_t k = TYPEOF(a) == LGLSXP
                       ? LOGICAL_GET_REGION(a, i, REGION_SIZE, buf_a)
                       : INTEGER_GET_REGION(a, i, REGION_SIZE, buf_a);
      if (TYPEOF(a) == LGLSXP) {
        LOGICAL_GET_REGION(b, i, REGION_SIZE, buf_b);
      } else {
        INTEGER_GET_REGION(b, i, REGION_SIZE, buf_b);
      }
      if (memcmp(buf_a, buf_b, k * sizeof(int)) != 0) return FALSE;
    }
    return TRUE;
  }
  case REALSXP: {
    double buf_a[REGION_SIZE], buf_b[REGION_SIZE];
    for (R_xlen_t i = 0; i < n; i += REGION_SIZE) {
      R_xlen_t k = REAL_GET_REGION(a, i, REGION_SIZE, buf_a);
      REAL_GET_REGION(b, i, REGION_SIZE, buf_b);
      for (R_xlen_t j = 0; j < k; j++) {
        if (!same_double(buf_a[j], buf_b[j])) return FALSE;
      }
    }
    return TRUE;
  }
  case CPLXSXP: {
    Rcomplex buf_a[REGION_SIZE], buf_b[REGION_SIZE];
    for (R_xlen_t i = 0; i < n; i += REGION_SIZE) {
      R_xlen_t k = COMPLEX_GET_REGION(a, i, REGION_SIZE, buf_a);
      COMPLEX_GET_REGION(b, i, REGION_SIZE, buf_b);
      for (R_xlen_t j = 0; j < k; j++) {
        if (!same_double(buf_a[j].r, buf_b[j].r) ||
            !same_double(buf_a[j].i, buf_b[j].i)) {
          return FALSE;
        }
      }
    }
    return TRUE;
  }
  case RAWSXP: {
    Rbyte buf_a[REGION_SIZE], buf_b[REGION_SIZE];
    for (R_xlen_t i = 0; i < n; i += REGION_SIZE) {
      R_xlen_t k = RAW_GET_REGION(a, i, REGION_SIZE, buf_a);
      RAW_GET_REGION(b, i, REGION_SIZE, buf_b);
      if (memcmp(buf_a, buf_b, k) != 0) return FALSE;
    }
    return TRUE;
  }
  case STRSXP:
    for (R_xlen_t i = 0; i < n; i++) {
      SEXP sa = STRING_ELT(a, i), sb = STRING_ELT(b, i);
      // strings in different encodings can be equal
      if (sa != sb && !R_compute_identical(sa, sb, 16)) return FALSE;
    }
    return TRUE;
  default:
    return FALSE; // # nocov
  }
}

// Whether `identical(stripped, strip_envs(x))`, without copying `x`. Parts that
// are the same object are equal, so this is fast for a call whose arguments
// are shared with `stripped`, whatever their size.
static Rboolean same_ignoring_envs(SEXP stripped, SEXP x) {
  R_CheckStack();
  if (stripped == x) return TRUE;
  // any environment, e.g. an R6 object, is stripped to the empty environment
  if (TYPEOF(x) == ENVSXP) return stripped == R_EmptyEnv;
  if (TYPEOF(stripped) != TYPEOF(x) || isObject(stripped) != isObject(x) ||
      isS4(stripped) != isS4(x)) {
    return FALSE;
  }
  switch (TYPEOF(x)) {
  case CLOSXP:
    // the bodies are compared as `identical()` does, without their bytecode,
    // as a function can be compiled between two calls
    return R_compute_identical(R_ClosureFormals(stripped), R_ClosureFormals(x),
                               16) &&
           R_compute_identical(R_ClosureExpr(stripped), R_ClosureExpr(x), 16) &&
           R_ClosureEnv(stripped) == R_EmptyEnv && same_attrib(stripped, x);
  case LGLSXP:
  case INTSXP:
  case REALSXP:
  case CPLXSXP:
  case STRSXP:
  case RAWSXP:
    return XLENGTH(stripped) == XLENGTH(x) &&
           same_atomic_elements(stripped, x) && same_attrib(stripped, x);
  case S4SXP:
    return same_attrib(stripped, x);
  case LANGSXP:
  case LISTSXP: {
    SEXP a = stripped, b = x;
    for (; a != R_NilValue && b != R_NilValue; a = CDR(a), b = CDR(b)) {
      if (TAG(a) != TAG(b) || !same_ignoring_envs(CAR(a), CAR(b))) {
        return FALSE;
      }
    }
    return a == b && same_attrib(stripped, x);
  }
  case VECSXP:
  case EXPRSXP: {
    R_xlen_t n = XLENGTH(x);
    if (XLENGTH(stripped) != n) return FALSE;
    for (R_xlen_t i = 0; i < n; i++) {
      if (!same_ignoring_envs(VECTOR_ELT(stripped, i), VECTOR_ELT(x, i))) {
        return FALSE;
      }
    }
    return same_attrib(stripped, x);
  }
  default:
    // `strip_envs()` leaves the other types as they are
    return R_compute_identical(stripped, x, 16);
  }
}

SEXP covr_same_ignoring_envs(SEXP stripped, SEXP x) {
  return ScalarLogical(same_ignoring_envs(stripped, x));
}

/* .Call calls */
extern SEXP covr_duplicate_(SEXP);
extern SEXP covr_reassign_function(SEXP, SEXP);
extern SEXP covr_address(SEXP);
extern SEXP covr_is_unforced_promise(SEXP, SEXP);
extern SEXP covr_weakref(SEXP);
extern SEXP covr_weakref_key(SEXP);
extern SEXP covr_strip_envs(SEXP);
extern SEXP covr_same_ignoring_envs(SEXP, SEXP);
extern SEXP covr_counter_add(SEXP);
extern SEXP covr_count(SEXP);
extern SEXP covr_branch(SEXP, SEXP);
extern SEXP covr_switch(SEXP, SEXP, SEXP, SEXP);
extern SEXP covr_set_fallbacks(SEXP, SEXP);
extern SEXP covr_count_auto(SEXP);
extern SEXP covr_counter_take(SEXP);
extern SEXP covr_counter_reset(SEXP);
extern SEXP covr_write_llvm_profile(SEXP);
extern SEXP covr_gcov_dump(void);

static const R_CallMethodDef CallEntries[] = {
    {"covr_duplicate_", (DL_FUNC)&covr_duplicate_, 1},
    {"covr_reassign_function", (DL_FUNC)&covr_reassign_function, 2},
    {"covr_address", (DL_FUNC)&covr_address, 1},
    {"covr_is_unforced_promise", (DL_FUNC)&covr_is_unforced_promise, 2},
    {"covr_weakref", (DL_FUNC)&covr_weakref, 1},
    {"covr_weakref_key", (DL_FUNC)&covr_weakref_key, 1},
    {"covr_strip_envs", (DL_FUNC)&covr_strip_envs, 1},
    {"covr_same_ignoring_envs", (DL_FUNC)&covr_same_ignoring_envs, 2},
    {"covr_counter_add", (DL_FUNC)&covr_counter_add, 1},
    {"covr_count", (DL_FUNC)&covr_count, 1},
    {"covr_branch", (DL_FUNC)&covr_branch, 2},
    {"covr_switch", (DL_FUNC)&covr_switch, 4},
    {"covr_set_fallbacks", (DL_FUNC)&covr_set_fallbacks, 2},
    {"covr_count_auto", (DL_FUNC)&covr_count_auto, 1},
    {"covr_counter_take", (DL_FUNC)&covr_counter_take, 1},
    {"covr_counter_reset", (DL_FUNC)&covr_counter_reset, 1},
    {"covr_write_llvm_profile", (DL_FUNC)&covr_write_llvm_profile, 1},
    {"covr_gcov_dump", (DL_FUNC)&covr_gcov_dump, 0},
    {NULL, NULL, 0}};

void R_init_covr(DllInfo *dll) {
  R_registerRoutines(dll, NULL, CallEntries, NULL, NULL);
  R_useDynamicSymbols(dll, FALSE);
  srcref_sym = install("srcref");
  srcfile_sym = install("srcfile");
  whole_srcref_sym = install("wholeSrcref");
}
