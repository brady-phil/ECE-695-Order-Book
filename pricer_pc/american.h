#ifndef AMERICAN_H
#define AMERICAN_H

#include "binomialOptions_common.h"

#define MAX_STEPS 4096

/* Price one option with a CRR tree. Extends NVIDIA's binomialOptionsCPU with puts,
   optional early exercise, and a cash dividend (escrowed: pvDiv is subtracted from S). */
real binomialAmericanCPU(TOptionData opt, int isCall, int american, real pvDiv, int steps);

#endif
