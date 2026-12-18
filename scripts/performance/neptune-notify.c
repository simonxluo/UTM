// SPDX-License-Identifier: MIT
// Build the notification functions from the same sources as the ring tests.
#include "npt_ring.h"
#include <stdio.h>
#include <time.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #expr); abort(); } } while (0)

static _Thread_local struct npt_ring *npt_ring_thread_current;
#include "notify.inc"

static int
notify_from_outside(void *arg)
{
   CHECK(!npt_ring_current());
   npt_context_notify_rings_feedback(arg);
   return 0;
}

static uint64_t
thread_time(void)
{
   struct timespec ts;
   CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) == 0);
   return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

int main(int argc, char **argv)
{
   struct npt_context ctx = {0};
   struct npt_ring rings[2] = {0};
   list_inithead(&ctx.rings);
   CHECK(mtx_init(&ctx.ring_mutex, mtx_plain) == thrd_success);
   for (int i = 0; i < 2; i++) {
      CHECK(mtx_init(&rings[i].mutex, mtx_plain) == thrd_success);
      CHECK(cnd_init(&rings[i].cond) == thrd_success);
      rings[i].context = &ctx;
      list_addtail(&rings[i].head, &ctx.rings);
   }
   npt_ring_thread_current = &rings[0];
   npt_context_notify_rings_feedback(&ctx);
#ifdef SKIP_SELF_WAKE
   CHECK(!rings[0].feedback_notify);
#else
   CHECK(rings[0].feedback_notify);
#endif
   CHECK(rings[1].feedback_notify);
   rings[0].feedback_notify = rings[1].feedback_notify = false;
   thrd_t worker;
   CHECK(thrd_create(&worker, notify_from_outside, &ctx) == thrd_success);
   CHECK(thrd_join(worker, NULL) == thrd_success);
   CHECK(rings[0].feedback_notify && rings[1].feedback_notify);
   npt_context_notify_rings_feedback(&ctx);
   CHECK(rings[0].feedback_notify); // Do not lose a prior wake from another thread.
   if (argc == 2) {
      int mode = atoi(argv[1]);
      if (mode != 2)
         list_del(&rings[1].head);
      if (mode == 0)
         npt_ring_thread_current = NULL;
      const unsigned reps = 250000;
      uint64_t start = thread_time();
      for (unsigned i = 0; i < reps; ++i)
         npt_context_notify_rings_feedback(&ctx);
      printf("%.4f\n", (double)(thread_time() - start) / reps);
   } else {
      puts("PASS current ring, peer ring, prior notification and off-ring worker");
   }
   for (int i = 0; i < 2; i++) {
      cnd_destroy(&rings[i].cond);
      mtx_destroy(&rings[i].mutex);
   }
   mtx_destroy(&ctx.ring_mutex);
   return 0;
}
