// SPDX-License-Identifier: MIT
// Exercise the actual Neptune polling loop with a fake monotonic clock,
// a D3D11 GetData stub, and D3D11/D3D12 fence stubs. No Metal or VM.
#include "npt_feedback.c"
#include <stdio.h>
#include <time.h>
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed line %d: %s\n", __LINE__, #test); abort(); } } while (0)
#define QUICK_NS (NPT_FEEDBACK_POLL_IDLE_INTERVAL_NS / 2)
#define WINDOW_NS (5 * NPT_FEEDBACK_POLL_IDLE_INTERVAL_NS)
#define NORMAL_NS NPT_FEEDBACK_POLL_IDLE_INTERVAL_NS
#define READY_VALUE 0xcafe1234u
static struct npt_context host;
static struct npt_feedback_entry query, other;
static struct npt_resource shm;
static struct hash_entry he;
static struct npt_query_feedback_slot query_slot;
static struct npt_d3d11_fence_feedback_slot fence_slot;
static void *vtable[128];
static void **self = vtable;
static uint64_t tick = 1000000000;
static _Atomic uint32_t clocks, get_calls, fence_reads;
static bool complete;
static uint64_t fence_value;
static int pins;
static bool detached;
static _Atomic unsigned ready;
static _Atomic bool go;

struct hash_entry *
_mesa_hash_table_search(struct hash_table *table, const void *key)
{
   return &he;
}

struct npt_resource *
npt_context_pin_shm_resource(struct npt_context *ctx, uint32_t id)
{
   CHECK(ctx == &host && id == 1 && !pins);
   if (detached)
      return NULL;
   ++pins;
   return &shm;
}

void
npt_context_unpin_resource(struct npt_context *ctx, struct npt_resource *resource)
{
   CHECK(ctx == &host && resource == &shm && pins == 1);
   --pins;
}

uint64_t npt_profile_now_ns(void) { ++clocks; return tick; }
void npt_log(const char *fmt, ...) { abort(); }

static HRESULT NPT_STDMETHODCALLTYPE
fake_get(void *ctx, ID3D11Asynchronous *q, void *buf, UINT size, UINT flags)
{
   CHECK(ctx == &self && q == (ID3D11Asynchronous *)&query && size == query.cookie && flags == 1);
   CHECK(pins == 1);
   ++get_calls;
   uint32_t value = READY_VALUE;
   memcpy(buf, &value, sizeof(value));
   return complete ? 0 : 1;
}

static UINT64 NPT_STDMETHODCALLTYPE
fake_read(void *obj)
{
   CHECK(obj == &self);
   CHECK(pins == 1);
   ++fence_reads;
   return fence_value;
}

static void
start(struct npt_feedback_entry *e, unsigned type, unsigned bytes)
{
   CHECK(!e->pending);
   *e = (struct npt_feedback_entry) {
      .type = type, .fb_res_id = 1, .cookie = bytes, .version = 42,
      .host_ctx = &self, .host_obj = type == NPT_FEEDBACK_TYPE_QUERY ? (void *)e : (void *)&self,
      .target_value = 3,
   };
   list_inithead(&e->pending_head);
   npt_feedback_state_lock(&host);
   npt_feedback_set_pending_locked(&host, e);
   npt_feedback_state_unlock(&host);
}

static void
reset_entry(struct npt_feedback_entry *e)
{
   npt_feedback_state_lock(&host);
   npt_feedback_clear_pending_locked(&host, e);
   npt_feedback_state_unlock(&host);
   CHECK(!pins);
}

static void
idle(uint64_t delta)
{
   tick += delta;
   npt_feedback_poll_idle(&host);
   CHECK(!pins);
}

static int
worker(void *unused)
{
   ++ready;
   while (!go)
      thrd_yield();
   npt_feedback_poll_idle(&host);
   return 0;
}

int
main(void)
{
#if !defined(__APPLE__) || !defined(__arm64__)
   puts("SKIP short pending-query probes require Apple Silicon");
   return 0;
#endif
   CHECK(mtx_init(&host.feedback.mutex, mtx_plain) == thrd_success);
   CHECK(mtx_init(&host.resource_mutex, mtx_plain) == thrd_success);
   list_inithead(&host.feedback.pending);
   host.feedback.table = (void *)&he;
   he.data = &shm;
   shm.fd_type = VIRGL_RESOURCE_FD_SHM;
   shm.size = sizeof(query_slot);
   shm.u.data = (uint8_t *)&query_slot;
   vtable[NPT_VTBL_ID3D11DeviceContext_GetData] =
      ((union { void *p; PFN_ID3D11DeviceContext_GetData f; }){ .f = fake_get }).p;
   vtable[NPT_VTBL_ID3D11Fence_GetCompletedValue] =
      ((union { void *p; PFN_ID3D11Fence_GetCompletedValue f; }){ .f = fake_read }).p;
   vtable[NPT_VTBL_ID3D12Fence_GetCompletedValue] =
      ((union { void *p; PFN_ID3D12Fence_GetCompletedValue f; }){ .f = fake_read }).p;

   npt_feedback_poll_idle(NULL);
   idle(0);
   CHECK(clocks == 0 && get_calls == 0);
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   idle(0);
   CHECK(get_calls == 1 && !query_slot.state);
   idle(QUICK_NS - 1);
   CHECK(get_calls == 1);
   ++tick;
   npt_feedback_poll_interval(&host, NORMAL_NS);
   CHECK(get_calls == 1);
   idle(0);
   CHECK(get_calls == 2 && !query_slot.state);
   npt_feedback_state_lock(&host);
   query.version++;
   npt_feedback_set_pending_locked(&host, &query);
   npt_feedback_state_unlock(&host);
   CHECK(host.feedback.pending_count == 1);
   // A successful wire response must publish pending results immediately.
   complete = true;
   npt_feedback_poll_interval(&host, 0);
   CHECK(get_calls == 3 && host.feedback.pending_count == 0);
   CHECK(atomic_load_explicit(&query_slot.state, memory_order_acquire) ==
         ((UINT64_C(43) << 32) | NPT_QUERY_FEEDBACK_FLAG_READY));
   uint32_t value;
   memcpy(&value, query_slot.result, sizeof(value));
   CHECK(value == READY_VALUE && !pins);
   complete = false;
   query_slot.state = 0;

   // Repeated End of an incomplete query must not extend a bounded fast path.
   tick += NORMAL_NS;
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   idle(0);
   idle(WINDOW_NS - QUICK_NS);
   npt_feedback_state_lock(&host);
   query.version++;
   npt_feedback_set_pending_locked(&host, &query);
   npt_feedback_state_unlock(&host);
   uint32_t initial = get_calls;
   idle(QUICK_NS);
   CHECK(get_calls == initial);
   idle(NORMAL_NS - QUICK_NS);
   CHECK(get_calls == initial + 1);
   reset_entry(&query);

   // Exactly one extra sample, then an ordinary poll on its original deadline.
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   initial = get_calls;
   idle(QUICK_NS);
   CHECK(get_calls == initial + 1);
   idle(NORMAL_NS - QUICK_NS - 1);
   CHECK(get_calls == initial + 1);
   idle(1);
   CHECK(get_calls == initial + 2);
   reset_entry(&query);

   // A successful extra probe starts a fresh interval for the next job.
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   initial = get_calls;
   complete = true;
   idle(QUICK_NS);
   CHECK(get_calls == initial + 1 && !query.pending);
   complete = false;
   query_slot.state = 0;
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 8);
   initial = get_calls;
   idle(QUICK_NS);
   CHECK(get_calls == initial);
   idle(NORMAL_NS - QUICK_NS);
   CHECK(get_calls == initial + 1);
   reset_entry(&query);

   // Adding a second pending task cancels acceleration until the list drains.
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   start(&other, NPT_FEEDBACK_TYPE_QUERY, 4);
   initial = get_calls;
   idle(QUICK_NS);
   CHECK(get_calls == initial);
   reset_entry(&other);
   idle(0);
   CHECK(get_calls == initial);
   reset_entry(&query);

   // The slot must not be accessed outside of the mapped resource.
   tick += NORMAL_NS;
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   detached = true;
   idle(0);
   CHECK(get_calls == initial && !query_slot.state);
   detached = false;
   tick += NORMAL_NS;
   shm.size = sizeof(query_slot) - 1;
   idle(0);
   CHECK(get_calls == initial && !query_slot.state);
   reset_entry(&query);
   shm.size = sizeof(fence_slot);
   shm.u.data = (uint8_t *)&fence_slot;
   for (unsigned kind = NPT_FEEDBACK_TYPE_FENCE; kind <= NPT_FEEDBACK_TYPE_FENCE12; ++kind) {
      start(&other, kind, 0);
      fence_value = 2;
      unsigned prev = fence_reads;
      idle(QUICK_NS);
      CHECK(fence_reads == prev);
      idle(NORMAL_NS - QUICK_NS);
      CHECK(fence_reads == prev + 1 && other.pending && fence_slot.completed_value == 2);
      fence_value = 3;
      idle(NORMAL_NS);
      CHECK(fence_reads == prev + 2 && !other.pending && fence_slot.completed_value == 3);
   }

   // A context that becomes multi-ring while a query is pending falls back.
   shm.u.data = (uint8_t *)&query_slot;
   shm.size = sizeof(query_slot);
   start(&query, NPT_FEEDBACK_TYPE_QUERY, 4);
   atomic_store_explicit(&host.multi_ring, true, memory_order_release);
   idle(QUICK_NS);
   CHECK(get_calls == initial);
   tick += NORMAL_NS - QUICK_NS;
   enum { workers = 6 };
   thrd_t threads[workers];
   for (int i = 0; i < workers; ++i)
      CHECK(thrd_create(&threads[i], worker, NULL) == thrd_success);
   const time_t start_time = time(NULL);
   while (ready != workers) {
      CHECK(time(NULL) - start_time < 5);
      thrd_yield();
   }
   go = true;
   for (int i = 0; i < workers; ++i)
      CHECK(thrd_join(threads[i], NULL) == thrd_success);
   CHECK(get_calls == initial + 1);
   reset_entry(&query);
   CHECK(!host.feedback.pending_count && list_is_empty(&host.feedback.pending));
   mtx_destroy(&host.feedback.mutex);
   mtx_destroy(&host.resource_mutex);
   puts("PASS polling intervals, pending versions, forced publication, deadlines, slots, fences, concurrent polls");
}
