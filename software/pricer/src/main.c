#include <math.h>
#include "xil_printf.h"
#include "xil_cache.h"
#include "xparameters.h"
#include "xtmrctr.h"
#include "american.h"
#include "chain.h"

#define TIMER_ID XPAR_XTMRCTR_0_BASEADDR /* AXI Timer base address (0x41c00000) */

static XTmrCtr timer;
static const int STEPS[] = {32, 64, 128, 256, 512, 1024};
static float prices[CHAIN_N_OPTIONS];

/* Price all options at the given tree size and return the cycles it took. */
static u32 price_chain(int steps) {
  const float pvDiv = CHAIN_DIVIDEND * expf(-CHAIN_RATE * CHAIN_T_DIV);
  u32 t0 = XTmrCtr_GetValue(&timer, 0);
  for (int i = 0; i < CHAIN_N_OPTIONS; i++) {
    TOptionData o = {CHAIN_S0, CHAIN_STRIKE[i], CHAIN_T, CHAIN_RATE, CHAIN_SIGMA_OPT[i]};
    prices[i] = binomialAmerican(o, CHAIN_IS_CALL[i], 1, pvDiv, steps);
  }
  return XTmrCtr_GetValue(&timer, 0) - t0;
}

/* Largest |price - reference| over the chain, in hundredths of a cent. */
static int max_error(void) {
  float worst = 0.0f;
  for (int i = 0; i < CHAIN_N_OPTIONS; i++) {
    float e = fabsf(prices[i] - CHAIN_REF_OPT[i]);
    worst = e > worst ? e : worst;
  }
  return (int)(worst * 10000.0f + 0.5f);
}

/* Print each option's price next to its reference, in 1/10000 dollars. */
static void print_chain(void) {
  xil_printf("strike type  price  reference  (x 0.0001 $)\r\n");
  for (int i = 0; i < CHAIN_N_OPTIONS; i++)
    xil_printf("%4d    %c  %7d  %7d\r\n", (int)CHAIN_STRIKE[i], CHAIN_IS_CALL[i] ? 'C' : 'P',
               (int)(prices[i] * 10000.0f + 0.5f), (int)(CHAIN_REF_OPT[i] * 10000.0f + 0.5f));
}

int main(void) {
  Xil_ICacheEnable();
  Xil_DCacheEnable();
  XTmrCtr_Initialize(&timer, TIMER_ID);
  XTmrCtr_SetOptions(&timer, 0, XTC_AUTO_RELOAD_OPTION);
  XTmrCtr_Reset(&timer, 0);
  XTmrCtr_Start(&timer, 0);

  xil_printf("\r\nIVV chain: %d options, AXI Timer at 100 MHz\r\n", CHAIN_N_OPTIONS);
  xil_printf("steps    cycles/chain   us/chain   max error (x 0.0001 $)\r\n");
  
  for (unsigned k = 0; k < sizeof(STEPS) / sizeof(STEPS[0]); k++) {
    u32 cyc = price_chain(STEPS[k]);
    xil_printf("%5d  %13d  %9d  %6d\r\n", STEPS[k], (int)cyc, (int)(cyc / 100), max_error());
  }

  price_chain(128);
  print_chain();
  return 0;
}
