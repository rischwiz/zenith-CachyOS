/**
 * @file src/platform/linux/portal_request.h
 * @brief Declarations for race-free xdg-desktop-portal Request/Response handling.
 *
 * Every portal method that may need user interaction (CreateSession, SelectDevices,
 * SelectSources, Start) returns a Request object path at once and delivers its result later
 * as an `org.freedesktop.portal.Request::Response` signal. A portal that can answer without
 * asking the user — e.g. when restoring a session from a token — may emit that signal before
 * the method call has even returned, so the subscription must exist before the call is made.
 * The request path is predictable from the caller's unique bus name and the `handle_token`
 * option, which is what @ref portal::request_t subscribes to.
 */
#pragma once

// standard includes
#include <chrono>
#include <memory>
#include <string>
#include <string_view>

// lib includes
#include <gio/gio.h>

namespace portal {
  /**
   * @brief Well-known bus name of the xdg-desktop-portal frontend.
   */
  constexpr const char *PORTAL_BUS_NAME = "org.freedesktop.portal.Desktop";

  /**
   * @brief How long to wait for a portal Response.
   *
   * Long enough for a person to answer a first-run permission dialog; a request that has
   * been answered never waits this long.
   */
  constexpr std::chrono::milliseconds REQUEST_TIMEOUT {std::chrono::seconds {60}};

  /**
   * @brief Convert a unique bus name into the sender component of a portal object path.
   *
   * The portal specification drops the leading ':' and replaces every '.' with '_',
   * so ":1.42" becomes "1_42".
   *
   * @param unique_name Unique bus name of the calling connection, e.g. ":1.42".
   * @return Sender component for request and session object paths.
   */
  std::string sender_path_component(std::string_view unique_name);

  /**
   * @brief Build the object path the portal will use for a request.
   *
   * @param unique_name Unique bus name of the calling connection.
   * @param token The `handle_token` option passed to the portal method.
   * @return `/org/freedesktop/portal/desktop/request/SENDER/TOKEN`.
   */
  std::string request_path(std::string_view unique_name, std::string_view token);

  /**
   * @brief A private GLib main context, pushed as the calling thread's default for its lifetime.
   *
   * D-Bus signal subscriptions dispatch on the thread-default context that was current when
   * they were made. Using a private context keeps portal waits independent of any other loop
   * running on the global default context, such as the Qt system tray, which would otherwise
   * own that context and starve the portal wait.
   */
  class main_context_t {
  public:
    /**
     * @brief Create the context and push it as the thread-default context.
     */
    main_context_t();

    /**
     * @brief Dispatch what is still pending on the context, then pop it from the calling thread
     * and release it.
     */
    ~main_context_t();

    /**
     * @brief Copy construction is disabled.
     */
    main_context_t(const main_context_t &) = delete;

    /**
     * @brief Copy assignment is disabled.
     */
    main_context_t &operator=(const main_context_t &) = delete;

    /**
     * @brief Return the wrapped GLib main context.
     *
     * @return Private main context, owned by this object.
     */
    GMainContext *get() const;

  private:
    GMainContext *ctx_;
  };

  /**
   * @brief One pending portal request, subscribed to its Response before the call is made.
   *
   * Usage: construct, pass @ref token() as the `handle_token` option, make the method call,
   * pass the returned object path to @ref track(), then @ref wait() for the response.
   */
  class request_t {
  public:
    /**
     * @brief Allocate a token, derive the expected request path and subscribe to its Response.
     *
     * @param conn Connection the portal method will be called on.
     * @param ctx Main context the subscription dispatches on and @ref wait() iterates.
     * @param portal_name Bus name the Response signal must come from.
     */
    request_t(GDBusConnection *conn, GMainContext *ctx, const char *portal_name = PORTAL_BUS_NAME);

    /**
     * @brief Drop the Response subscription.
     */
    ~request_t();

    /**
     * @brief Copy construction is disabled.
     */
    request_t(const request_t &) = delete;

    /**
     * @brief Copy assignment is disabled.
     */
    request_t &operator=(const request_t &) = delete;

    /**
     * @brief Return the `handle_token` to pass to the portal method.
     *
     * @return Token unique within this process.
     */
    const std::string &token() const;

    /**
     * @brief Return the request object path currently subscribed to.
     *
     * @return Request object path.
     */
    const std::string &path() const;

    /**
     * @brief Follow the request path the portal actually returned.
     *
     * Portals older than version 0.9 do not derive the path from the token; in that case
     * the subscription moves to the returned path.
     *
     * @param returned_path Object path returned by the portal method call.
     */
    void track(std::string_view returned_path);

    /**
     * @brief Wait for the Response signal.
     *
     * Returns at once if the response already arrived.
     *
     * @param timeout Longest time to wait.
     * @return The `(ua{sv})` response parameters (caller owns the reference), or nullptr on timeout.
     */
    GVariant *wait(std::chrono::milliseconds timeout = REQUEST_TIMEOUT);

  private:
    /**
     * @brief State shared with the signal callback; outlives this object if a dispatch is pending.
     */
    struct state_t {
      GVariant *response = nullptr;  ///< Response parameters, once received.
      GMainLoop *loop = nullptr;  ///< Loop to quit when the response arrives, while waiting.

      /**
       * @brief Release a response nobody collected.
       */
      ~state_t();
    };

    /**
     * @brief Signal callback: keep the first Response and stop the waiting loop.
     *
     * @param conn Connection the signal arrived on.
     * @param sender Sender of the signal.
     * @param path Object path of the signal.
     * @param iface Interface of the signal.
     * @param signal Signal name.
     * @param parameters Response parameters `(ua{sv})`.
     * @param user_data Heap-allocated `std::shared_ptr<state_t>`.
     */
    static void on_response(GDBusConnection *conn, const gchar *sender, const gchar *path, const gchar *iface, const gchar *signal, GVariant *parameters, gpointer user_data);

    /**
     * @brief Release the callback's reference to the state once GDBus no longer needs it.
     *
     * @param user_data Heap-allocated `std::shared_ptr<state_t>`.
     */
    static void free_state(gpointer user_data);

    /**
     * @brief Subscribe to the Response signal on a request path.
     *
     * @param path Request object path.
     */
    void subscribe(const std::string &path);

    /**
     * @brief Drop the current Response subscription, if any.
     */
    void unsubscribe();

    GDBusConnection *conn_;
    GMainContext *ctx_;
    std::string portal_name_;
    std::string token_;
    std::string path_;
    guint subscription_ = 0;
    std::shared_ptr<state_t> state_;
  };
}  // namespace portal
