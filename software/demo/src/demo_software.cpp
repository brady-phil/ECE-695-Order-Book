#include "demo_software.h"

// Placeholder
demo_result run_software(const unsigned char *image, size_t len, const uint16_t locate[2], demo_progress_fn progress)
{
  (void)image;
  (void)len;
  (void)locate;
  (void)progress;
  demo_result res = {1, 0, 0, DEMO_HASH_INIT, {0, 0}, {0, 0}};
  return res;
}