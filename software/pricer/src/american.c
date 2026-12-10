/* Derived from binomialOptionsCPU in NVIDIA cuda-samples v12.4 (binomialOptions_gold.cpp).
   Changes: C instead of C++, single precision (expf/sqrtf), puts, early exercise,
   escrowed cash dividend, and the tree size as an argument.
 */

/* Copyright (c) 2022, NVIDIA CORPORATION. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 *  * Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *  * Neither the name of NVIDIA CORPORATION nor the names of its
 *    contributors may be used to endorse or promote products derived
 *    from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT OWNER OR
 * CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 * EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 * PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 * PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
 * OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#include <math.h>
#include "american.h"

static float payoff(float s, float x, int isCall) {
  float d = isCall ? s - x : x - s;
  return d > 0.0f ? d : 0.0f;
}


float binomialAmerican(TOptionData opt, int isCall, int american, float pvDiv, int steps) {
  static float V[MAX_STEPS + 1];
  const float S = opt.S - pvDiv;
  const float dt = opt.T / (float)steps;
  const float vDt = opt.V * sqrtf(dt);
  const double ud = exp((double)opt.V * sqrt((double)opt.T / steps));
  const double dd = 1.0 / ud;
  const double dfd = exp(-(double)opt.R * ((double)opt.T / steps)); 
  const double pud = (1.0 / dfd - dd) / (ud - dd);
  const float u2 = (float)(ud * ud);
  const float puByDf = (float)(pud * dfd);
  const float pdByDf = (float)((1.0 - pud) * dfd); 

  for (int i = 0; i <= steps; i++)
    V[i] = payoff(S * expf(vDt * (float)(2 * i - steps)), opt.X, isCall);

  for (int i = steps; i > 0; i--) {
    float s = S * expf(-vDt * (float)(i - 1));
    for (int j = 0; j <= i - 1; j++) {
      float hold = puByDf * V[j + 1] + pdByDf * V[j];
      if (american) {
        float ex = isCall ? s - opt.X : opt.X - s;
        hold = hold > ex ? hold : ex;
      }
      V[j] = hold;
      s *= u2;
    }
  }
  return V[0];
}
