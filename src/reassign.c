#define USE_RINTERNALS
#include <R.h>
#include <Rversion.h>
#include <Rinternals.h>
#include <R_ext/Error.h>
#include <R_ext/Rdynload.h>
#include <Rdefines.h>
#include <stdlib.h>  // for NULL
#include <stdint.h> // for uint64_t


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
#define R_ClosureEnv(x) CLOENV(x)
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

static SEXP srcref_sym, srcfile_sym, whole_srcref_sym;

static Rboolean has_env(SEXP x);

static SEXP attr_has_env(SEXP tag, SEXP value, void *data) {
  if (tag == srcref_sym || tag == srcfile_sym || tag == whole_srcref_sym) {
    return NULL;
  }
  // any non-NULL value stops the iteration
  return has_env(value) ? value : NULL;
}

static Rboolean has_env(SEXP x) {
  switch (TYPEOF(x)) {
  case ENVSXP:
    return x != R_EmptyEnv;
  case CLOSXP:
    if (R_ClosureEnv(x) != R_EmptyEnv) return TRUE;
    break;
  case LANGSXP:
  case LISTSXP:
    for (SEXP node = x; node != R_NilValue; node = CDR(node)) {
      if (has_env(CAR(node))) return TRUE;
    }
    break;
  case VECSXP:
  case EXPRSXP:
    for (R_xlen_t i = 0, n = XLENGTH(x); i < n; i++) {
      if (has_env(VECTOR_ELT(x, i))) return TRUE;
    }
    break;
  default:
    break;
  }
  return R_mapAttrib(x, attr_has_env, NULL) != NULL;
}

// Whether `x` is an environment other than the empty environment, a function
// whose environment isn't the empty environment, or holds one in its elements
// (if it is a call, pairlist or list) or attributes, at any depth. Source
// references are skipped, as their `srcfile` environment is needed to report
// the test.
SEXP covr_has_env(SEXP x) { return ScalarLogical(has_env(x)); }

// The 1-based indices of the elements of the call, pairlist or list `x` for
// which `has_env()` is TRUE.
SEXP covr_env_elements(SEXP x) {
  R_xlen_t n = xlength(x);
  SEXP out = PROTECT(allocVector(INTSXP, n));
  int *p = INTEGER(out);
  R_xlen_t k = 0;
  switch (TYPEOF(x)) {
  case LANGSXP:
  case LISTSXP: {
    int i = 1;
    for (SEXP node = x; node != R_NilValue; node = CDR(node), i++) {
      if (has_env(CAR(node))) p[k++] = i;
    }
    break;
  }
  case VECSXP:
  case EXPRSXP:
    for (R_xlen_t i = 0; i < n; i++) {
      if (has_env(VECTOR_ELT(x, i))) p[k++] = (int)(i + 1);
    }
    break;
  default:
    break;
  }
  out = xlengthgets(out, k);
  UNPROTECT(1);
  return out;
}

/* .Call calls */
extern SEXP covr_duplicate_(SEXP);
extern SEXP covr_reassign_function(SEXP, SEXP);
extern SEXP covr_address(SEXP);
extern SEXP covr_is_unforced_promise(SEXP, SEXP);
extern SEXP covr_weakref(SEXP);
extern SEXP covr_weakref_key(SEXP);
extern SEXP covr_has_env(SEXP);
extern SEXP covr_env_elements(SEXP);
extern SEXP covr_counter_add(SEXP);
extern SEXP covr_count(SEXP);
extern SEXP covr_branch(SEXP, SEXP);
extern SEXP covr_switch(SEXP, SEXP, SEXP);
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
    {"covr_has_env", (DL_FUNC)&covr_has_env, 1},
    {"covr_env_elements", (DL_FUNC)&covr_env_elements, 1},
    {"covr_counter_add", (DL_FUNC)&covr_counter_add, 1},
    {"covr_count", (DL_FUNC)&covr_count, 1},
    {"covr_branch", (DL_FUNC)&covr_branch, 2},
    {"covr_switch", (DL_FUNC)&covr_switch, 3},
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
