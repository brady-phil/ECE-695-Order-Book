// PC test of the pricer on the IVV chain from chain.h.
// Usage: ./pricer [steps]   (default 800; CHAIN_REF_OPT is from a 4096-step double tree)
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "american.h"
#include "chain.h"

extern "C" void BlackScholesCall(real &callResult, TOptionData optionData);

static TOptionData option(int i) {
  TOptionData o = {CHAIN_S0, CHAIN_STRIKE[i], CHAIN_T, CHAIN_RATE, CHAIN_SIGMA_OPT[i]};
  return o;
}

static void price_chain(int steps) {
  const real pvDiv = CHAIN_DIVIDEND * (real)exp(-CHAIN_RATE * CHAIN_T_DIV);
  double maxErr = 0;
  printf("strike  type  bid     ask     price     ref       diff\n");
  for (int i = 0; i < CHAIN_N_OPTIONS; i++) {
    real p = binomialAmericanCPU(option(i), CHAIN_IS_CALL[i], 1, pvDiv, steps);
    double diff = p - CHAIN_REF_OPT[i];
    maxErr = fabs(diff) > maxErr ? fabs(diff) : maxErr;
    printf("%6.1f  %s     %6.2f  %6.2f  %8.4f  %8.4f  %+.5f\n", CHAIN_STRIKE[i],
           CHAIN_IS_CALL[i] ? "C" : "P", CHAIN_BID[i], CHAIN_ASK[i], p, CHAIN_REF_OPT[i], diff);
  }
  printf("max |price - ref| = %.5f\n", maxErr);
}

static void check_black_scholes(int steps) {
  double maxErr = 0;
  for (int i = 0; i < CHAIN_N_OPTIONS; i++) {
    if (!CHAIN_IS_CALL[i]) continue;
    real bs, tree = binomialAmericanCPU(option(i), 1, 0, 0, steps);
    BlackScholesCall(bs, option(i));
    maxErr = fabs(tree - bs) > maxErr ? fabs(tree - bs) : maxErr;
  }
  printf("European calls, no dividend: max |tree - Black-Scholes| = %.5f\n", maxErr);
}

static void time_chain(int steps) {
  const real pvDiv = CHAIN_DIVIDEND * (real)exp(-CHAIN_RATE * CHAIN_T_DIV);
  const int reps = 20;
  clock_t t0 = clock();
  volatile real sink = 0;
  for (int r = 0; r < reps; r++)
    for (int i = 0; i < CHAIN_N_OPTIONS; i++)
      sink += binomialAmericanCPU(option(i), CHAIN_IS_CALL[i], 1, pvDiv, steps);
  double ms = 1000.0 * (clock() - t0) / CLOCKS_PER_SEC / reps;
  printf("one chain of %d options, %d steps: %.3f ms on this PC\n", CHAIN_N_OPTIONS, steps, ms);
}

int main(int argc, char **argv) {
  int steps = argc > 1 ? atoi(argv[1]) : 800;
  if (steps < 1 || steps > MAX_STEPS) { fprintf(stderr, "steps must be 1..%d\n", MAX_STEPS); return 1; }
  printf("real is %s, %d steps\n", sizeof(real) == 4 ? "float" : "double", steps);
  price_chain(steps);
  check_black_scholes(steps);
  time_chain(steps);
  return 0;
}
