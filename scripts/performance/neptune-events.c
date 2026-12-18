// SPDX-License-Identifier: MIT
// Build with neptune-events.py. The ring, header decoder and event lifetime
// paths are upstream code. Replace the D3D calls and the event table backend.
#include "npt_ring.h"
#include "npt_dispatch.h"
#include "npt_library.h"
#include <stdio.h>
#include <sys/qos.h>
#include <time.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #expr); abort(); } } while (0)

static struct npt_event_proxy *proxy;
static struct hash_entry entry;
static int closes, removals, wakes, polls, logs;
struct npt_profile npt_profile;

struct hash_entry *
_mesa_hash_table_search_pre_hashed(struct hash_table *table, uint32_t hash, const void *key)
{
   return proxy && proxy->token == *(const uint64_t *)key ? &entry : NULL;
}

void _mesa_hash_table_remove(struct hash_table *table, struct hash_entry *e)
{
   CHECK(e == &entry);
   removals++;
   proxy = NULL;
}

static void close_proxy(void *handle)
{
   CHECK(handle == &entry);
   closes++;
}

struct npt_d3d_library *npt_renderer_get_library(void)
{
   static struct npt_d3d_library lib = { .pfn_event_close = close_proxy };
   return &lib;
}

void npt_log(const char *fmt, ...) { logs++; }
void npt_profile_dump(const char *reason) { }
uint64_t npt_profile_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
void npt_ring_wake(struct npt_ring *ring) { wakes++; }
void npt_ring_settle_watches(struct npt_ring *ring, uint32_t head) { abort(); }
void npt_feedback_poll_interval(struct npt_context *ctx, uint64_t ns) { polls++; }

// Synthetic COM methods. Invoke the real token replacement while dispatching
// and check that pins survive through the last instruction of the method.
static void npt_dispatch_com_call(struct npt_dispatch_context *dispatch,
                                  uint16_t iface, uint8_t method,
                                  uint32_t flags, uint64_t id)
{
   if (!method)
      return;
   if (method == 10) {
      CHECK(!npt_event_handle_replace(dispatch, 0));
      CHECK(!npt_event_handle_replace(dispatch, 999));
      return;
   }
   for (unsigned i = 0; i < method; i++)
      CHECK(npt_event_handle_replace(dispatch, id) == &entry);
   CHECK(proxy->refcount == 1 + (method > 8 ? 8 : method));
   if (flags == 1)
      npt_cs_decoder_set_fatal(dispatch->decoder);
   if (flags == 2) {
      npt_event_release(dispatch->data, id);
      CHECK(proxy && !closes && proxy->refcount == method);
   }
}

static void npt_dispatch_toplevel(struct npt_dispatch_context *ctx,
                                  uint32_t group, uint32_t id, uint32_t flags)
{
   abort();
}

bool npt_transport_dispatch(struct npt_context *ctx, struct npt_dispatch_context *d,
                            struct npt_cs_decoder *dec, struct npt_cs_encoder *enc,
                            const struct npt_command_header *hdr)
{
   return false;
}

#include "dispatch.inc"
#include "ring.inc"

static uint64_t thread_time_ns(void)
{
   struct timespec now;
   CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) == 0);
   return now.tv_sec * UINT64_C(1000000000) + now.tv_nsec;
}

int main(int argc, char **argv)
{
   static struct npt_context ctx;
   static struct npt_ring ring;
   static atomic_uint head;
   ctx.event_proxies = (struct hash_table *)&entry;
   ctx.dispatch.data = &ctx;
   CHECK(mtx_init(&ctx.event_mutex, mtx_plain) == thrd_success);
   ring.id = 1;
   ring.control.head = &head;
   npt_ring_init_dispatch(&ring, &ctx);
   CHECK(npt_cs_decoder_init(&ring.decoder, &ctx.cs_fatal_error) == 0);
   proxy = calloc(1, sizeof(*proxy));
   CHECK(proxy);
   proxy->token = 77;
   proxy->proxy.handle = &entry;
   proxy->refcount = 1;
   entry.data = proxy;

   enum { batch = 128 };
   struct npt_command_header cmds[batch];
   for (unsigned i = 0; i < batch; i++)
      cmds[i] = (struct npt_command_header){
         .cmd_type = 0xff000000, .cmd_size = sizeof(cmds[i]), .object_id = 77
      };
   const uint8_t *bytes = (const uint8_t *)cmds;
   if (argc == 2) {
      const unsigned stride = atoi(argv[1]);
      if (stride)
         for (unsigned i = 0; i < batch; i += stride)
            cmds[i].cmd_type++;
      // Match npt_ring_thread's single-ring QoS, only for this short-lived thread.
      CHECK(pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0);
      const unsigned reps = 32768;
      uint64_t start = thread_time_ns();
      for (unsigned i = 0; i < reps; i++)
         CHECK(npt_ring_submit_cmd(&ring, bytes, sizeof(cmds), i * sizeof(cmds)));
      uint64_t ns = thread_time_ns() - start;
      CHECK(head == reps * sizeof(cmds) && proxy->refcount == 1 && !logs);
      CHECK(polls == reps * batch / NPT_FEEDBACK_POLL_CHECK_EVERY);
      printf("%.4f\n", (double)ns / (batch * reps));
   } else {
      atomic_store(&ring.peer_waiters, 1);
      atomic_store(&ring.peer_wake_at, 0);
      for (unsigned i = 0; i <= 10; i++) {
         cmds[0].cmd_type = 0xff000000 + i;
         CHECK(npt_ring_submit_cmd(&ring, bytes, sizeof(*cmds), 0u - (uint32_t)sizeof(*cmds)));
         CHECK(proxy->refcount == 1 && head == 0);
      }
      CHECK(logs == 1 && wakes == 11);
      cmds[0].cmd_type = 0xff000001;
      cmds[0].cmd_flags = 1;
      CHECK(!npt_ring_submit_cmd(&ring, bytes, sizeof(*cmds), 0));
      CHECK(ctx.cs_fatal_error && head == 0 && proxy->refcount == 1);
      ctx.cs_fatal_error = false;
      CHECK(!npt_ring_submit_cmd(&ring, bytes, sizeof(*cmds) - 1, 0));
      CHECK(ctx.cs_fatal_error && head == 0 && proxy->refcount == 1);
      ctx.cs_fatal_error = false;
      cmds[0].cmd_flags = 2;
      CHECK(npt_ring_submit_cmd(&ring, bytes, sizeof(*cmds), 0));
      CHECK(!proxy && closes == 1 && removals == 1 && head == sizeof(*cmds));
      puts("PASS pins 0..8, overflow, misses, fatal, truncated header, release during use, head wrap and peer wake");
   }
   free(proxy);
   npt_cs_decoder_fini(&ring.decoder);
   mtx_destroy(&ctx.event_mutex);
   return 0;
}
