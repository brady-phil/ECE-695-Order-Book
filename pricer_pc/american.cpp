#include <math.h>
#include "american.h"

static real payoff(real s, real x, int isCall) {
  real d = isCall ? s - x : x - s;
  return d > (real)0 ? d : (real)0;
}

real binomialAmericanCPU(TOptionData opt, int isCall, int american, real pvDiv, int steps) {
  static real V[MAX_STEPS + 1];
  const real S = opt.S - pvDiv;
  const real dt = opt.T / (real)steps;
  const real vDt = opt.V * (real)sqrt(dt);
  const real u = (real)exp(vDt);
  const real d = (real)exp(-vDt);
  const real pu = ((real)exp(opt.R * dt) - d) / (u - d);
  const real puByDf = pu * (real)exp(-opt.R * dt);
  const real pdByDf = ((real)1.0 - pu) * (real)exp(-opt.R * dt);

  for (int i = 0; i <= steps; i++)
    V[i] = payoff(S * (real)exp(vDt * (real)(2 * i - steps)), opt.X, isCall);

  for (int i = steps; i > 0; i--) {
    real s = S * (real)exp(-vDt * (real)(i - 1));    /* lowest node of level i-1 */
    for (int j = 0; j <= i - 1; j++) {
      real hold = puByDf * V[j + 1] + pdByDf * V[j];
      if (american) {
        real ex = isCall ? s - opt.X : opt.X - s;
        hold = hold > ex ? hold : ex;
      }
      V[j] = hold;
      s *= u * u;
    }
  }
  return V[0];
}
