#ifndef AMERICAN_H
#define AMERICAN_H

#include "binomialOptions_common.h"

#define MAX_STEPS 1024

/* Price one option with a CRR tree in single precision, with puts, optional early
   exercise, and an escrowed cash dividend (pvDiv). */
float binomialAmerican(TOptionData opt, int isCall, int american, float pvDiv, int steps);

#endif
