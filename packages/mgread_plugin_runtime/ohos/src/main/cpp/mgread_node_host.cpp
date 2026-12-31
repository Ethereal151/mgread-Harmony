// Owns the process-scoped embedded Node VM and its dedicated thread. The
// libuv loop must keep serving source-resource HTTP after a bridge invocation
// returns. Queue wakeups only interrupt the poll: tasks run outside libuv
// callbacks because Call/Await may themselves drive the non-reentrant loop.
#include <condition_variable>
#include <chrono>
#include <deque>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <set>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

#include <uv.h>
#include "cppgc/platform.h"
#include "node.h"
#include <napi/native_api.h>

namespace {

constexpr char kNodeVersion[] = "26.10.0";

std::string Utf8(napi_env env, napi_value value) {
  size_t length = 0;
  napi_get_value_string_utf8(env, value, nullptr, 0, &length);
  std::string result(length, '\0');
  napi_get_value_string_utf8(env, value, result.data(), result.size() + 1, &length);
  result.resize(length);
  return result;
}

napi_value StringValue(napi_env env, const std::string& value) {
  napi_value result;
  napi_create_string_utf8(env, value.data(), value.size(), &result);
  return result;
}

class NodeHost {
 public:
  NodeHost() = default;
  ~NodeHost() { Dispose(); }

  void Initialize(std::string runtime_root, std::string data_root, std::string inbox_root) {
    auto completion = std::make_shared<std::promise<void>>();
    auto future = completion->get_future();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_ && !thread_.joinable()) {
        // A validated plugin import restarts the same process-scoped host.
        // Disposal has already joined the old VM thread at this point.
        disposed_ = false;
        cancellation_ids_.clear();
      }
      if (disposed_) throw std::runtime_error("runtime_disposed");
      if (!thread_.joinable()) thread_ = std::thread(&NodeHost::Run, this);
      EnqueueLocked([this, runtime_root = std::move(runtime_root), data_root = std::move(data_root),
                     inbox_root = std::move(inbox_root), completion]() mutable {
        try {
          if (initialization_error_) std::rethrow_exception(initialization_error_);
          if (!initialized_) {
            try {
              Start(runtime_root, data_root, inbox_root);
            } catch (...) {
              initialization_error_ = std::current_exception();
              throw;
            }
          }
          completion->set_value();
        } catch (...) {
          try { completion->set_exception(std::current_exception()); } catch (...) {}
        }
      });
    }
    future.get();
  }

  std::string Invoke(const std::string& request_id, const std::string& method,
                     const std::string& params_json, double deadline) {
    auto completion = std::make_shared<std::promise<std::string>>();
    auto future = completion->get_future();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_) throw std::runtime_error("runtime_disposed");
      if (!thread_.joinable()) throw std::runtime_error("runtime_not_initialized");
      EnqueueLocked([this, request_id, method, params_json, deadline,
                     completion]() mutable {
        try {
          completion->set_value(Call("__mgreadInvokeJson", {request_id, method, params_json}, deadline, request_id));
          std::lock_guard<std::mutex> lock(mutex_);
          cancellation_ids_.erase(request_id);
        }
        catch (...) {
          std::lock_guard<std::mutex> lock(mutex_);
          cancellation_ids_.erase(request_id);
          try { completion->set_exception(std::current_exception()); } catch (...) {}
        }
      });
    }
    return future.get();
  }

  napi_value InvokeAsync(napi_env env, const std::string& request_id, const std::string& method,
                         const std::string& params_json, double deadline) {
    napi_deferred deferred;
    napi_value promise;
    napi_create_promise(env, &deferred, &promise);
    auto* invocation = new AsyncInvocation{
      this, nullptr, deferred, request_id, method, params_json, deadline, false, {}};
    napi_value resource_name;
    napi_create_string_utf8(env, "mgread-node-invocation", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_async_work(env, nullptr, resource_name, &NodeHost::ExecuteAsync,
          &NodeHost::CompleteAsync, invocation, &invocation->work) != napi_ok ||
        napi_queue_async_work(env, invocation->work) != napi_ok) {
      napi_value message = StringValue(env, "runtime_invocation_queue_failed");
      napi_value error;
      napi_create_error(env, nullptr, message, &error);
      napi_reject_deferred(env, deferred, error);
      if (invocation->work != nullptr) napi_delete_async_work(env, invocation->work);
      delete invocation;
    }
    return promise;
  }

  bool Cancel(const std::string& request_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (disposed_ || !thread_.joinable()) return false;
    cancellation_ids_.insert(request_id);
    return true;
  }

  std::string RuntimePaths() {
    std::lock_guard<std::mutex> lock(mutex_);
    return "{\"dataRoot\":\"" + JsonEscape(data_root_) +
      "\",\"inboxRoot\":\"" + JsonEscape(inbox_root_) + "\"}";
  }

  std::string MaterializeTransfer(const std::string& token,
                                  const std::string& destination) {
    auto completion = std::make_shared<std::promise<std::string>>();
    auto future = completion->get_future();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_) throw std::runtime_error("runtime_disposed");
      if (!thread_.joinable()) throw std::runtime_error("runtime_not_initialized");
      EnqueueLocked([this, token, destination, completion]() mutable {
        try {
          completion->set_value(Call("__mgreadMaterializeTransferJson", {token, destination}, 0));
        } catch (...) {
          try { completion->set_exception(std::current_exception()); } catch (...) {}
        }
      });
    }
    return future.get();
  }

  std::string Restart() {
    auto completion = std::make_shared<std::promise<std::string>>();
    auto future = completion->get_future();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_ || !thread_.joinable() || !initialized_) {
        throw std::runtime_error("runtime_not_initialized");
      }
      EnqueueLocked([this, completion]() mutable {
        try {
          completion->set_value(Call("__mgreadRestartCoreJson", {data_root_, inbox_root_}, 0));
        } catch (...) {
          try { completion->set_exception(std::current_exception()); } catch (...) {}
        }
      });
    }
    return future.get();
  }

  napi_value RestartAsync(napi_env env) {
    napi_deferred deferred;
    napi_value promise;
    napi_create_promise(env, &deferred, &promise);
    auto* restart = new AsyncRestart{this, nullptr, deferred, false, {}, {}};
    napi_value resource_name;
    napi_create_string_utf8(env, "mgread-node-restart", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_async_work(env, nullptr, resource_name, &NodeHost::ExecuteRestartAsync,
          &NodeHost::CompleteRestartAsync, restart, &restart->work) != napi_ok ||
        napi_queue_async_work(env, restart->work) != napi_ok) {
      napi_value message = StringValue(env, "runtime_restart_queue_failed");
      napi_value error;
      napi_create_error(env, nullptr, message, &error);
      napi_reject_deferred(env, deferred, error);
      if (restart->work != nullptr) napi_delete_async_work(env, restart->work);
      delete restart;
    }
    return promise;
  }

  napi_value InitializeAsync(napi_env env, std::string runtime, std::string data, std::string inbox) {
    napi_deferred deferred;
    napi_value promise;
    napi_create_promise(env, &deferred, &promise);
    auto* init = new AsyncInitialize{this, nullptr, deferred, std::move(runtime), std::move(data), std::move(inbox), {}};
    napi_value name;
    napi_create_string_utf8(env, "mgread-node-initialize", NAPI_AUTO_LENGTH, &name);
    if (napi_create_async_work(env, nullptr, name, ExecuteInitializeAsync,
          CompleteInitializeAsync, init, &init->work) != napi_ok ||
        napi_queue_async_work(env, init->work) != napi_ok) {
      napi_value error;
      napi_create_error(env, nullptr, StringValue(env, "runtime_initialize_queue_failed"), &error);
      napi_reject_deferred(env, deferred, error);
      if (init->work != nullptr) napi_delete_async_work(env, init->work);
      delete init;
    }
    return promise;
  }

  void Dispose() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_) return;
      disposed_ = true;
      if (thread_.joinable()) {
        EnqueueLocked([this] {
          if (initialized_) {
            try { Call("__mgreadStopJson", {}, 0); } catch (...) {}
          }
        });
      }
    }
    if (thread_.joinable()) thread_.join();
  }

  void SetProgress(napi_env env, napi_value callback) {
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (progress_function_tsfn_ != nullptr) {
      napi_release_threadsafe_function(progress_function_tsfn_, napi_tsfn_abort);
      progress_function_tsfn_ = nullptr;
    }
    if (progress_function_ != nullptr) {
      napi_delete_reference(env, progress_function_);
      progress_function_ = nullptr;
    }
    napi_create_reference(env, callback, 1, &progress_function_);
    napi_value resource_name;
    napi_create_string_utf8(env, "mgread-node-host", NAPI_AUTO_LENGTH, &resource_name);
    napi_create_threadsafe_function(env, callback, nullptr, resource_name, 32, 1, this,
      nullptr, this, &NodeHost::ProgressOnJs, &progress_function_tsfn_);
  }

  void SetBrowserSessionCallback(napi_env env, napi_value callback) {
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (browser_function_tsfn_ != nullptr) {
      napi_release_threadsafe_function(browser_function_tsfn_, napi_tsfn_abort);
      browser_function_tsfn_ = nullptr;
    }
    if (browser_function_ != nullptr) {
      napi_delete_reference(env, browser_function_);
      browser_function_ = nullptr;
    }
    napi_create_reference(env, callback, 1, &browser_function_);
    napi_value resource_name;
    napi_create_string_utf8(env, "mgread-node-browser", NAPI_AUTO_LENGTH, &resource_name);
    napi_create_threadsafe_function(env, callback, nullptr, resource_name, 32, 1, this,
      nullptr, this, &NodeHost::BrowserOnJs, &browser_function_tsfn_);
  }

  void ClearBrowserSessionCallback(napi_env env) {
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (browser_function_tsfn_ != nullptr) {
      napi_release_threadsafe_function(browser_function_tsfn_, napi_tsfn_abort);
      browser_function_tsfn_ = nullptr;
    }
    if (browser_function_ != nullptr) {
      napi_delete_reference(env, browser_function_);
      browser_function_ = nullptr;
    }
  }

  void ResolveBrowserSession(const std::string& request_id, const std::string& response) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (disposed_ || !thread_.joinable()) return;
    }
    {
      std::lock_guard<std::mutex> lock(browser_mutex_);
      browser_responses_.emplace_back(request_id, response);
    }
    if (browser_async_initialized_) uv_async_send(&browser_async_);
  }

  void CancelBrowserSession(const std::string& request_id) {
    if (request_id.empty()) return;
    auto* request = new BrowserPayload{
      request_id,
      "{\"operation\":\"cancel\",\"jobId\":" + JsonEscape(request_id) + "}",
    };
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (browser_function_tsfn_ == nullptr ||
        napi_call_threadsafe_function(browser_function_tsfn_, request, napi_tsfn_nonblocking) != napi_ok) {
      delete request;
    }
  }

  void ReportProgress(const std::string& payload) {
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (progress_function_tsfn_ != nullptr) {
      auto* copy = new std::string(payload);
      if (napi_call_threadsafe_function(progress_function_tsfn_, copy, napi_tsfn_nonblocking) != napi_ok) {
        delete copy;
      }
    }
  }

  void ClearProgress(napi_env env) {
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (progress_function_tsfn_ != nullptr) {
      napi_release_threadsafe_function(progress_function_tsfn_, napi_tsfn_abort);
      progress_function_tsfn_ = nullptr;
    }
    if (progress_function_ != nullptr) {
      napi_delete_reference(env, progress_function_);
      progress_function_ = nullptr;
    }
  }

 private:
  struct BrowserPayload {
    std::string request_id;
    std::string payload;
  };

  struct AsyncInvocation {
    NodeHost* host;
    napi_async_work work;
    napi_deferred deferred;
    std::string request_id;
    std::string method;
    std::string params_json;
    double deadline;
    bool failed;
    std::string response;
    std::string error;
  };

  struct AsyncRestart {
    NodeHost* host;
    napi_async_work work;
    napi_deferred deferred;
    bool failed;
    std::string response;
    std::string error;
  };

  struct AsyncInitialize {
    NodeHost* host;
    napi_async_work work;
    napi_deferred deferred;
    std::string runtime;
    std::string data;
    std::string inbox;
    std::string error;
  };

  static void ExecuteInitializeAsync(napi_env, void* data) {
    auto* init = static_cast<AsyncInitialize*>(data);
    try {
      init->host->Initialize(init->runtime, init->data, init->inbox);
    } catch (const std::exception& error) {
      init->error = error.what();
    }
  }

  static void CompleteInitializeAsync(napi_env env, napi_status status, void* data) {
    auto* init = static_cast<AsyncInitialize*>(data);
    if (status != napi_ok || !init->error.empty()) {
      napi_value error;
      napi_create_error(env, nullptr, StringValue(env, init->error.empty() ? "runtime_initialize_cancelled" : init->error), &error);
      napi_reject_deferred(env, init->deferred, error);
    } else {
      napi_value result;
      napi_get_undefined(env, &result);
      napi_resolve_deferred(env, init->deferred, result);
    }
    napi_delete_async_work(env, init->work);
    delete init;
  }

  static void ExecuteAsync(napi_env, void* data) {
    auto* invocation = static_cast<AsyncInvocation*>(data);
    try {
      invocation->response = invocation->host->Invoke(
        invocation->request_id, invocation->method, invocation->params_json, invocation->deadline);
    } catch (const std::exception& error) {
      invocation->failed = true;
      invocation->error = error.what();
    }
  }

  static void CompleteAsync(napi_env env, napi_status status, void* data) {
    auto* invocation = static_cast<AsyncInvocation*>(data);
    if (status != napi_ok || invocation->failed) {
      napi_value message = StringValue(env, invocation->failed ? invocation->error : "runtime_invocation_cancelled");
      napi_value error;
      napi_create_error(env, nullptr, message, &error);
      napi_reject_deferred(env, invocation->deferred, error);
    } else {
      napi_resolve_deferred(env, invocation->deferred, StringValue(env, invocation->response));
    }
    napi_delete_async_work(env, invocation->work);
    delete invocation;
  }

  static void ExecuteRestartAsync(napi_env, void* data) {
    auto* restart = static_cast<AsyncRestart*>(data);
    try {
      restart->response = restart->host->Restart();
    } catch (const std::exception& error) {
      restart->failed = true;
      restart->error = error.what();
    }
  }

  static void CompleteRestartAsync(napi_env env, napi_status status, void* data) {
    auto* restart = static_cast<AsyncRestart*>(data);
    if (status != napi_ok || restart->failed) {
      napi_value message = StringValue(env, restart->failed ? restart->error : "runtime_restart_cancelled");
      napi_value error;
      napi_create_error(env, nullptr, message, &error);
      napi_reject_deferred(env, restart->deferred, error);
    } else {
      napi_resolve_deferred(env, restart->deferred, StringValue(env, restart->response));
    }
    napi_delete_async_work(env, restart->work);
    delete restart;
  }

  void EnqueueLocked(std::function<void()> task) {
    queue_.emplace_back(std::move(task));
    // mutex_ protects publication/closure of this cross-thread wakeup handle.
    if (task_async_initialized_) uv_async_send(&task_async_);
    condition_.notify_one();
  }

  void Run() {
    for (;;) {
      std::function<void()> task;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        // Before startup there is no libuv loop to wait on. Once initialized,
        // wait in libuv instead so HTTP, timers and stream callbacks stay live.
        if (!initialized_) {
          condition_.wait(lock, [this] { return !queue_.empty() || disposed_; });
        }
        if (queue_.empty() && disposed_) break;
        if (!queue_.empty()) {
          task = std::move(queue_.front());
          queue_.pop_front();
        }
      }
      if (task) task();
      // Give I/O a turn even when bridge work is queued; otherwise block until
      // I/O, a timer, or EnqueueLocked wakes the loop, without idle polling.
      if (initialized_) PumpEvents(task ? UV_RUN_NOWAIT : UV_RUN_ONCE);
    }
    if (initialized_) Stop();
  }

  void PumpEvents(uv_run_mode mode) {
    v8::Locker locker(isolate_);
    v8::Isolate::Scope isolate_scope(isolate_);
    v8::HandleScope handle_scope(isolate_);
    v8::Context::Scope context_scope(setup_->context());
    uv_run(setup_->event_loop(), mode);
    platform_->DrainTasks(isolate_);
    isolate_->PerformMicrotaskCheckpoint();
  }

  void Start(const std::string& runtime_root, const std::string& data_root,
             const std::string& inbox_root) {
    runtime_root_ = runtime_root;
    data_root_ = data_root;
    inbox_root_ = inbox_root;
    std::vector<std::string> args = {"mgread-node-host", "--no-warnings",
      // HarmonyOS enforces W^X and rejects the RWX code range V8 normally
      // reserves. V8 exposes no runtime toggle for that choice on this version,
      // so the only supported route is to disable runtime executable memory.
      "--jitless"};
    initialization_ = node::InitializeOncePerProcess(args, {
      node::ProcessInitializationFlags::kNoInitializeV8,
      node::ProcessInitializationFlags::kNoInitializeNodeV8Platform,
      node::ProcessInitializationFlags::kDisableNodeOptionsEnv,
      node::ProcessInitializationFlags::kNoInitializeCppgc,
      node::ProcessInitializationFlags::kNoDefaultSignalHandling,
    });
    if (initialization_->early_return() || !initialization_->errors().empty()) {
      throw std::runtime_error("node_process_initialization_failed");
    }
    platform_ = node::MultiIsolatePlatform::Create(4);
    v8::V8::InitializePlatform(platform_.get());
    cppgc::InitializeProcess(platform_->GetPageAllocator());
    v8::V8::Initialize();
    std::vector<std::string> errors;
    setup_ = node::CommonEnvironmentSetup::Create(platform_.get(), &errors,
      initialization_->args(), initialization_->exec_args(),
      static_cast<node::EnvironmentFlags::Flags>(
        node::EnvironmentFlags::kNoCreateInspector |
        node::EnvironmentFlags::kNoGlobalSearchPaths |
        node::EnvironmentFlags::kNoNativeAddons));
    if (!setup_ || !errors.empty()) throw std::runtime_error("node_environment_creation_failed");
    isolate_ = setup_->isolate();
    env_ = setup_->env();
    v8::Locker locker(isolate_);
    v8::Isolate::Scope isolate_scope(isolate_);
    v8::HandleScope handle_scope(isolate_);
    v8::Context::Scope context_scope(setup_->context());
    node::SetProcessExitHandler(env_, [](node::Environment* environment, int) { node::Stop(environment); });
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (uv_async_init(setup_->event_loop(), &task_async_, [](uv_async_t*) {}) != 0) {
        throw std::runtime_error("node_task_async_init_failed");
      }
      task_async_initialized_ = true;
    }
    if (uv_async_init(setup_->event_loop(), &browser_async_, &NodeHost::BrowserAsync) != 0) {
      throw std::runtime_error("node_browser_async_init_failed");
    }
    browser_async_.data = this;
    browser_async_initialized_ = true;
    InstallProgressCallback();
    InstallBrowserCallback();
    const std::string dist = runtime_root + "/dist/desktop-runtime.js";
    const std::string bootstrap =
      "globalThis.__mgreadStartCoreJson = async (dataRoot, inboxRoot) => {"
      " const fs = process.getBuiltinModule('fs');"
      " let mod; try { mod = process.getBuiltinModule('module').createRequire(" + Quote(dist) + ")(" + Quote(dist) + "); }"
      " catch (e) { const state = fs.existsSync(" + Quote(dist) + ") ? String(fs.statSync(" + Quote(dist) + ").size) : 'missing';"
      " throw new Error('runtime_load:' + state + ':' + String(e?.stack ?? e)); }"
      " const core = new mod.DesktopRuntime({dataRoot, pluginImportInboxRoot: inboxRoot, embedded: true, debugHttpAllowed: true, "
      " browserSession: { request: async request => {"
      " const browserRequestId = 'embedded-browser-' + (++globalThis.__mgreadBrowserRequestSequence);"
      " const cancel = () => globalThis.__mgreadCancelBrowserRequestJson(browserRequestId);"
      " request.signal?.addEventListener('abort', cancel, {once:true});"
      " try { return JSON.parse(await globalThis.__mgreadBrowserRequestJson(browserRequestId, JSON.stringify(request))); }"
      " finally { request.signal?.removeEventListener('abort', cancel); } } }, "
      " onProgress: p => globalThis.__mgreadReportProgress(JSON.stringify(p))});"
      " await core.start(); const hello = await core.invokeEmbedded('runtime.hello', {});"
      " if (!hello.ok) throw new Error('runtime_hello_failed'); globalThis.__mgreadCore = core; return JSON.stringify({ok:true}); };"
      " globalThis.__mgreadBrowserRequestSequence = 0;"
      " const active = new Map();"
      " globalThis.__mgreadInvokeJson = async (id, method, params, deadline) => {"
      " const c = new AbortController(); active.set(id,c); try {"
      " return JSON.stringify(await globalThis.__mgreadCore.invokeEmbedded(method, JSON.parse(params), deadline, c.signal));"
      " } catch (e) { return JSON.stringify({ok:false,error:{code:'internal',message:String(e?.message ?? e)}}); }"
      " finally { active.delete(id); } };"
      " globalThis.__mgreadCancelJson = id => { const c=active.get(id); if (!c) return false; c.abort(); return true; };"
      " globalThis.__mgreadMaterializeTransferJson = async (token, destination) => {"
      " return JSON.stringify(await globalThis.__mgreadCore.materializeTransferEmbedded(token, destination)); };"
      " globalThis.__mgreadRestartCoreJson = async (dataRoot, inboxRoot) => {"
      " if (globalThis.__mgreadCore) await globalThis.__mgreadCore.stop();"
      " return globalThis.__mgreadStartCoreJson(dataRoot, inboxRoot); };"
      " globalThis.__mgreadStopJson = async () => { if (globalThis.__mgreadCore) await globalThis.__mgreadCore.stop(); globalThis.__mgreadCore=undefined; return JSON.stringify({ok:true}); };";
    node::ModuleData entry;
    entry.set_source(bootstrap);
    entry.set_format(node::ModuleFormat::kModule);
    entry.set_resource_name("embedded:mgread-ohos-bootstrap.mjs");
    if (node::LoadEnvironment(env_, &entry).IsEmpty()) throw std::runtime_error("node_bootstrap_failed");
    Call("__mgreadStartCoreJson", {data_root, inbox_root}, 0);
    initialized_ = true;
  }

  std::string Call(const std::string& function, const std::vector<std::string>& strings,
                   double number, const std::string& cancellable_request = {}) {
    v8::Locker locker(isolate_);
    v8::Isolate::Scope isolate_scope(isolate_);
    v8::HandleScope handle_scope(isolate_);
    v8::Context::Scope context_scope(setup_->context());
    v8::Local<v8::Value> property;
    if (!setup_->context()->Global()->Get(setup_->context(), ToV8(function)).ToLocal(&property) || !property->IsFunction()) {
      throw std::runtime_error("node_global_function_missing");
    }
    std::vector<v8::Local<v8::Value>> values;
    for (const auto& value : strings) values.push_back(ToV8(value));
    if (number != 0) values.push_back(v8::Number::New(isolate_, number));
    v8::Local<v8::Value> result;
    if (!property.As<v8::Function>()->Call(setup_->context(), setup_->context()->Global(), values.size(), values.data()).ToLocal(&result)) {
      throw std::runtime_error("node_call_failed");
    }
    return Await(result, cancellable_request);
  }

  std::string Await(v8::Local<v8::Value> value, const std::string& cancellable_request) {
    if (value->IsPromise()) {
      auto promise = value.As<v8::Promise>();
      const auto started = std::chrono::steady_clock::now();
      bool cancellation_delivered = false;
      while (promise->State() == v8::Promise::kPending) {
        if (!cancellable_request.empty() && !cancellation_delivered && IsCancelled(cancellable_request)) {
          Call("__mgreadCancelJson", {cancellable_request}, 0);
          cancellation_delivered = true;
        }
        uv_run(setup_->event_loop(), UV_RUN_NOWAIT);
        platform_->DrainTasks(isolate_);
        isolate_->PerformMicrotaskCheckpoint();
        if (std::chrono::steady_clock::now() - started > std::chrono::minutes(2)) {
          throw std::runtime_error("node_promise_timeout");
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
      }
      if (promise->State() == v8::Promise::kRejected) {
        std::string message = "node_promise_rejected";
        v8::String::Utf8Value reason(isolate_, promise->Result());
        if (*reason && reason.length() > 0) {
          message += ": ";
          message.append(*reason, reason.length());
        }
        throw std::runtime_error(message);
      }
      value = promise->Result();
    }
    v8::String::Utf8Value text(isolate_, value);
    return *text ? std::string(*text, text.length()) : std::string();
  }

  bool IsCancelled(const std::string& request_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    return cancellation_ids_.contains(request_id);
  }

  v8::Local<v8::String> ToV8(const std::string& value) {
    return v8::String::NewFromUtf8(isolate_, value.c_str(), v8::NewStringType::kNormal, value.size()).ToLocalChecked();
  }

  static std::string Quote(const std::string& value) {
    std::string result = "\"";
    for (const char character : value) {
      if (character == '\\' || character == '"') result += '\\';
      result += character;
    }
    return result + "\"";
  }

  static std::string JsonEscape(const std::string& value) {
    std::string result;
    result.reserve(value.size() + 8);
    for (const unsigned char character : value) {
      if (character == '\\' || character == '"') result += '\\';
      if (character == '\n') { result += "\\n"; continue; }
      if (character == '\r') { result += "\\r"; continue; }
      if (character == '\t') { result += "\\t"; continue; }
      result += static_cast<char>(character);
    }
    return result;
  }

  static std::string FileUrl(const std::string& path) {
    std::string url = "file://";
    for (const char character : path) url += character == '\\' ? '/' : character;
    return url;
  }

  void InstallProgressCallback() {
    auto callback = v8::FunctionTemplate::New(isolate_, &NodeHost::ProgressFromNode,
      v8::External::New(isolate_, this))->GetFunction(setup_->context()).ToLocalChecked();
    setup_->context()->Global()->Set(setup_->context(), ToV8("__mgreadReportProgress"), callback).Check();
  }

  void InstallBrowserCallback() {
    auto callback = v8::FunctionTemplate::New(isolate_, &NodeHost::BrowserFromNode,
      v8::External::New(isolate_, this))->GetFunction(setup_->context()).ToLocalChecked();
    setup_->context()->Global()->Set(setup_->context(), ToV8("__mgreadBrowserRequestJson"), callback).Check();
    auto cancel = v8::FunctionTemplate::New(isolate_, &NodeHost::CancelBrowserFromNode,
      v8::External::New(isolate_, this))->GetFunction(setup_->context()).ToLocalChecked();
    setup_->context()->Global()->Set(setup_->context(), ToV8("__mgreadCancelBrowserRequestJson"), cancel).Check();
  }

  v8::Local<v8::Promise> RequestBrowser(const std::string& request_id, const std::string& payload) {
    v8::Local<v8::Promise::Resolver> resolver =
      v8::Promise::Resolver::New(setup_->context()).ToLocalChecked();
    const std::string effective_request_id = request_id.empty()
      ? "browser-" + std::to_string(++browser_sequence_)
      : request_id;
    browser_resolvers_.emplace(effective_request_id, v8::Global<v8::Promise::Resolver>(isolate_, resolver));
    auto* request = new BrowserPayload{effective_request_id, payload};
    std::lock_guard<std::mutex> lock(callback_mutex_);
    if (browser_function_tsfn_ == nullptr ||
        napi_call_threadsafe_function(browser_function_tsfn_, request, napi_tsfn_nonblocking) != napi_ok) {
      delete request;
      browser_resolvers_.erase(effective_request_id);
      resolver->Reject(setup_->context(), ToV8("browser_host_unavailable")).Check();
    }
    return resolver->GetPromise();
  }

  void ResolveBrowserSessionOnNode(const std::string& request_id, const std::string& response) {
    const auto found = browser_resolvers_.find(request_id);
    if (found == browser_resolvers_.end()) return;
    v8::Local<v8::Promise::Resolver> resolver = found->second.Get(isolate_);
    resolver->Resolve(setup_->context(), ToV8(response)).Check();
    found->second.Reset();
    browser_resolvers_.erase(found);
  }

  static void BrowserAsync(uv_async_t* handle) {
    auto* host = static_cast<NodeHost*>(handle->data);
    host->DrainBrowserResponses();
  }

  void DrainBrowserResponses() {
    std::deque<std::pair<std::string, std::string>> responses;
    {
      std::lock_guard<std::mutex> lock(browser_mutex_);
      responses.swap(browser_responses_);
    }
    for (const auto& response : responses) {
      ResolveBrowserSessionOnNode(response.first, response.second);
    }
  }

  static void ProgressFromNode(const v8::FunctionCallbackInfo<v8::Value>& info) {
    auto* host = static_cast<NodeHost*>(v8::Local<v8::External>::Cast(info.Data())->Value());
    if (info.Length() == 0) return;
    v8::String::Utf8Value value(info.GetIsolate(), info[0]);
    if (*value) host->ReportProgress(std::string(*value, value.length()));
  }

  static void BrowserFromNode(const v8::FunctionCallbackInfo<v8::Value>& info) {
    auto* host = static_cast<NodeHost*>(v8::Local<v8::External>::Cast(info.Data())->Value());
    if (info.Length() != 2 || !info[0]->IsString() || !info[1]->IsString()) {
      info.GetIsolate()->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8(info.GetIsolate(), "browser_request_requires_json").ToLocalChecked()));
      return;
    }
    v8::String::Utf8Value request_id(info.GetIsolate(), info[0]);
    v8::String::Utf8Value value(info.GetIsolate(), info[1]);
    info.GetReturnValue().Set(host->RequestBrowser(
      *request_id ? std::string(*request_id, request_id.length()) : std::string(),
      *value ? std::string(*value, value.length()) : std::string()));
  }

  static void CancelBrowserFromNode(const v8::FunctionCallbackInfo<v8::Value>& info) {
    auto* host = static_cast<NodeHost*>(v8::Local<v8::External>::Cast(info.Data())->Value());
    if (info.Length() != 1 || !info[0]->IsString()) return;
    v8::String::Utf8Value value(info.GetIsolate(), info[0]);
    host->CancelBrowserSession(*value ? std::string(*value, value.length()) : std::string());
  }

  static void ProgressOnJs(napi_env env, napi_value callback, void*, void* data) {
    auto* payload = static_cast<std::string*>(data);
    napi_value argument = StringValue(env, *payload);
    napi_call_function(env, nullptr, callback, 1, &argument, nullptr);
    delete payload;
  }

  static void BrowserOnJs(napi_env env, napi_value callback, void*, void* data) {
    auto* request = static_cast<BrowserPayload*>(data);
    napi_value arguments[2] = {
      StringValue(env, request->request_id),
      StringValue(env, request->payload),
    };
    napi_call_function(env, nullptr, callback, 2, arguments, nullptr);
    delete request;
  }

  void Stop() {
    if (setup_ && env_ && isolate_) {
      {
        v8::Locker locker(isolate_);
        v8::Isolate::Scope isolate_scope(isolate_);
        v8::HandleScope handle_scope(isolate_);
        v8::Context::Scope context_scope(setup_->context());
        for (auto& entry : browser_resolvers_) entry.second.Reset();
        browser_resolvers_.clear();
        {
          std::lock_guard<std::mutex> lock(mutex_);
          if (task_async_initialized_) {
            task_async_initialized_ = false;
            uv_close(reinterpret_cast<uv_handle_t*>(&task_async_), nullptr);
          }
        }
        if (browser_async_initialized_) {
          uv_close(reinterpret_cast<uv_handle_t*>(&browser_async_), nullptr);
          uv_run(setup_->event_loop(), UV_RUN_NOWAIT);
          browser_async_initialized_ = false;
        }
        env_ = nullptr;
      }
      // CommonEnvironmentSetup disposes its isolate. All V8 scopes must
      // have exited before that disposal, including on test/runtime teardown.
      setup_.reset();
      isolate_ = nullptr;
    }
    if (platform_) {
      cppgc::ShutdownProcess();
      v8::V8::Dispose();
      v8::V8::DisposePlatform();
      platform_.reset();
    }
    if (initialization_) {
      node::TearDownOncePerProcess();
      initialization_.reset();
    }
    initialized_ = false;
  }

  std::mutex mutex_;
  std::condition_variable condition_;
  uv_async_t task_async_{};
  bool task_async_initialized_ = false;
  std::deque<std::function<void()>> queue_;
  std::thread thread_;
  bool disposed_ = false;
  bool initialized_ = false;
  std::exception_ptr initialization_error_;
  std::set<std::string> cancellation_ids_;
  std::string runtime_root_;
  std::string data_root_;
  std::string inbox_root_;
  std::shared_ptr<node::InitializationResult> initialization_;
  std::unique_ptr<node::MultiIsolatePlatform> platform_;
  std::unique_ptr<node::CommonEnvironmentSetup> setup_;
  v8::Isolate* isolate_ = nullptr;
  node::Environment* env_ = nullptr;
  std::mutex callback_mutex_;
  napi_ref progress_function_ = nullptr;
  napi_threadsafe_function progress_function_tsfn_ = nullptr;
  napi_ref browser_function_ = nullptr;
  napi_threadsafe_function browser_function_tsfn_ = nullptr;
  uint64_t browser_sequence_ = 0;
  std::unordered_map<std::string, v8::Global<v8::Promise::Resolver>> browser_resolvers_;
  std::mutex browser_mutex_;
  std::deque<std::pair<std::string, std::string>> browser_responses_;
  uv_async_t browser_async_{};
  bool browser_async_initialized_ = false;
};

NodeHost& Host() {
  static NodeHost host;
  return host;
}

napi_value Initialize(napi_env env, napi_callback_info info) {
  size_t argc = 3; napi_value argv[3];
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 3) { napi_throw_error(env, "invalid_arguments", "initialize expects three paths"); return nullptr; }
  try { Host().Initialize(Utf8(env, argv[0]), Utf8(env, argv[1]), Utf8(env, argv[2])); }
  catch (const std::exception& error) { napi_throw_error(env, "runtime_start_failed", error.what()); return nullptr; }
  napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value InitializeAsync(napi_env env, napi_callback_info info) {
  size_t argc = 3; napi_value argv[3];
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 3) { napi_throw_error(env, "invalid_arguments", "initializeAsync expects three paths"); return nullptr; }
  return Host().InitializeAsync(env, Utf8(env, argv[0]), Utf8(env, argv[1]), Utf8(env, argv[2]));
}

napi_value Invoke(napi_env env, napi_callback_info info) {
  size_t argc = 4; napi_value argv[4];
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 4) { napi_throw_error(env, "invalid_arguments", "invoke expects four arguments"); return nullptr; }
  double deadline = 0; napi_get_value_double(env, argv[3], &deadline);
  try {
    return StringValue(env, Host().Invoke(Utf8(env, argv[0]), Utf8(env, argv[1]), Utf8(env, argv[2]), deadline));
  } catch (const std::exception& error) { napi_throw_error(env, "runtime_invocation_failed", error.what()); return nullptr; }
}

napi_value InvokeAsync(napi_env env, napi_callback_info info) {
  size_t argc = 4; napi_value argv[4];
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 4) { napi_throw_error(env, "invalid_arguments", "invokeAsync expects four arguments"); return nullptr; }
  double deadline = 0; napi_get_value_double(env, argv[3], &deadline);
  return Host().InvokeAsync(env, Utf8(env, argv[0]), Utf8(env, argv[1]), Utf8(env, argv[2]), deadline);
}

napi_value Cancel(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value argv[1]; napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  napi_value result; napi_get_boolean(env, argc == 1 && Host().Cancel(Utf8(env, argv[0])), &result); return result;
}

napi_value RuntimePaths(napi_env env, napi_callback_info) {
  return StringValue(env, Host().RuntimePaths());
}

napi_value MaterializeTransfer(napi_env env, napi_callback_info info) {
  size_t argc = 2; napi_value argv[2];
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 2) { napi_throw_error(env, "invalid_arguments", "materializeTransfer expects two paths"); return nullptr; }
  try {
    return StringValue(env, Host().MaterializeTransfer(Utf8(env, argv[0]), Utf8(env, argv[1])));
  } catch (const std::exception& error) { napi_throw_error(env, "runtime_transfer_failed", error.what()); return nullptr; }
}

napi_value Restart(napi_env env, napi_callback_info) {
  try { return StringValue(env, Host().Restart()); }
  catch (const std::exception& error) { napi_throw_error(env, "runtime_restart_failed", error.what()); return nullptr; }
}

napi_value RestartAsync(napi_env env, napi_callback_info) {
  return Host().RestartAsync(env);
}

napi_value SetProgress(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value argv[1]; napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 1) { napi_throw_error(env, "invalid_arguments", "setProgressCallback expects a function"); return nullptr; }
  Host().SetProgress(env, argv[0]); napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value SetBrowserSessionCallback(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value argv[1]; napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 1) { napi_throw_error(env, "invalid_arguments", "setBrowserSessionCallback expects a function"); return nullptr; }
  Host().SetBrowserSessionCallback(env, argv[0]); napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value ResolveBrowserSession(napi_env env, napi_callback_info info) {
  size_t argc = 2; napi_value argv[2]; napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 2) { napi_throw_error(env, "invalid_arguments", "resolveBrowserSession expects two strings"); return nullptr; }
  Host().ResolveBrowserSession(Utf8(env, argv[0]), Utf8(env, argv[1]));
  napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value CancelBrowserSession(napi_env env, napi_callback_info info) {
  size_t argc = 1; napi_value argv[1]; napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc != 1) { napi_throw_error(env, "invalid_arguments", "cancelBrowserSession expects one string"); return nullptr; }
  Host().CancelBrowserSession(Utf8(env, argv[0]));
  napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value ClearBrowserSessionCallback(napi_env env, napi_callback_info) {
  Host().ClearBrowserSessionCallback(env);
  napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value Dispose(napi_env env, napi_callback_info) {
  Host().Dispose();
  Host().ClearProgress(env);
  napi_value result; napi_get_undefined(env, &result); return result;
}

napi_value RuntimeVersion(napi_env env, napi_callback_info) { return StringValue(env, kNodeVersion); }
napi_value NativeNodeHostAvailable(napi_env env, napi_callback_info) {
  napi_value result;
  napi_get_boolean(env, true, &result);
  return result;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor properties[] = {
    {"initialize", nullptr, Initialize, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"initializeAsync", nullptr, InitializeAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"invoke", nullptr, Invoke, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"invokeAsync", nullptr, InvokeAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cancelInvocation", nullptr, Cancel, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"runtimePaths", nullptr, RuntimePaths, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"materializeTransfer", nullptr, MaterializeTransfer, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restart", nullptr, Restart, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restartAsync", nullptr, RestartAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setProgressCallback", nullptr, SetProgress, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setBrowserSessionCallback", nullptr, SetBrowserSessionCallback, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"resolveBrowserSession", nullptr, ResolveBrowserSession, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cancelBrowserSession", nullptr, CancelBrowserSession, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"clearBrowserSessionCallback", nullptr, ClearBrowserSessionCallback, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"dispose", nullptr, Dispose, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"runtimeVersion", nullptr, RuntimeVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"nativeNodeHostAvailable", nullptr, NativeNodeHostAvailable, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(properties) / sizeof(properties[0]), properties);
  return exports;
}

}  // namespace

static napi_module g_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = "mgread_node_host",
  .nm_priv = nullptr,
  .reserved = {nullptr, nullptr, nullptr, nullptr},
};

extern "C" __attribute__((constructor)) void RegisterMgReadNodeHost() { napi_module_register(&g_module); }
