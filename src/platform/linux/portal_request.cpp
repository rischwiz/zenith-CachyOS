/**
 * @file src/platform/linux/portal_request.cpp
 * @brief Definitions for race-free xdg-desktop-portal Request/Response handling.
 */
// standard includes
#include <algorithm>
#include <atomic>
#include <format>
#include <utility>

// local includes
#include "portal_request.h"

namespace {
  constexpr std::string_view REQUEST_PATH_PREFIX = "/org/freedesktop/portal/desktop/request/";
  constexpr const char *REQUEST_IFACE = "org.freedesktop.portal.Request";

  /**
   * @brief Timeout callback: stop the waiting loop.
   *
   * @param user_data The GMainLoop to quit.
   * @return G_SOURCE_REMOVE, the timeout fires once.
   */
  gboolean on_timeout(gpointer user_data) {
    g_main_loop_quit(static_cast<GMainLoop *>(user_data));
    return G_SOURCE_REMOVE;
  }
}  // namespace

namespace portal {
  std::string sender_path_component(std::string_view unique_name) {
    if (unique_name.starts_with(':')) {
      unique_name.remove_prefix(1);
    }
    std::string sender {unique_name};
    std::ranges::replace(sender, '.', '_');
    return sender;
  }

  std::string request_path(std::string_view unique_name, std::string_view token) {
    return std::format("{}{}/{}", REQUEST_PATH_PREFIX, sender_path_component(unique_name), token);
  }

  main_context_t::main_context_t():
      ctx_ {g_main_context_new()} {
    g_main_context_push_thread_default(ctx_);
  }

  main_context_t::~main_context_t() {
    // Unsubscribing does not free a request's state there and then: GDBus dispatches the destroy
    // notify later, from this context. Run whatever is pending, or the state (and, through the
    // subscription's reference, the context itself) leaks with it.
    while (g_main_context_iteration(ctx_, FALSE)) {
    }
    g_main_context_pop_thread_default(ctx_);
    g_main_context_unref(ctx_);
  }

  GMainContext *main_context_t::get() const {
    return ctx_;
  }

  void request_t::on_response(GDBusConnection *, const gchar *, const gchar *, const gchar *, const gchar *, GVariant *parameters, gpointer user_data) {
    const auto &state = *static_cast<std::shared_ptr<state_t> *>(user_data);
    if (!state->response) {
      state->response = g_variant_ref(parameters);
    }
    if (state->loop) {
      g_main_loop_quit(state->loop);
    }
  }

  void request_t::free_state(gpointer user_data) {
    delete static_cast<std::shared_ptr<state_t> *>(user_data);
  }

  request_t::state_t::~state_t() {
    if (response) {
      g_variant_unref(response);
    }
  }

  request_t::request_t(GDBusConnection *conn, GMainContext *ctx, const char *portal_name):
      conn_ {conn},
      ctx_ {ctx},
      portal_name_ {portal_name},
      state_ {std::make_shared<state_t>()} {
    static std::atomic<unsigned> request_count {0};
    token_ = std::format("zenith{}", ++request_count);
    subscribe(request_path(g_dbus_connection_get_unique_name(conn_), token_));
  }

  request_t::~request_t() {
    unsubscribe();
  }

  const std::string &request_t::token() const {
    return token_;
  }

  const std::string &request_t::path() const {
    return path_;
  }

  void request_t::track(std::string_view returned_path) {
    if (returned_path.empty() || returned_path == path_) {
      return;
    }
    unsubscribe();
    subscribe(std::string {returned_path});
  }

  GVariant *request_t::wait(std::chrono::milliseconds timeout) {
    if (!state_->response) {
      GMainLoop *loop = g_main_loop_new(ctx_, FALSE);
      GSource *timer = g_timeout_source_new(static_cast<guint>(timeout.count()));
      g_source_set_callback(timer, on_timeout, loop, nullptr);
      g_source_attach(timer, ctx_);

      state_->loop = loop;
      g_main_loop_run(loop);
      state_->loop = nullptr;

      g_source_destroy(timer);
      g_source_unref(timer);
      g_main_loop_unref(loop);
    }
    return std::exchange(state_->response, nullptr);
  }

  void request_t::subscribe(const std::string &path) {
    path_ = path;
    // The context must be thread-default while subscribing: GDBus dispatches the signal there.
    g_main_context_push_thread_default(ctx_);
    subscription_ = g_dbus_connection_signal_subscribe(
      conn_,
      portal_name_.c_str(),
      REQUEST_IFACE,
      "Response",
      path_.c_str(),
      nullptr,
      G_DBUS_SIGNAL_FLAGS_NONE,
      on_response,
      new std::shared_ptr<state_t>(state_),
      free_state
    );
    g_main_context_pop_thread_default(ctx_);
  }

  void request_t::unsubscribe() {
    if (subscription_) {
      g_dbus_connection_signal_unsubscribe(conn_, subscription_);
      subscription_ = 0;
    }
  }
}  // namespace portal
