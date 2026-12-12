/**
 * @file tests/unit/platform/linux/test_portal_request.cpp
 * @brief Test src/platform/linux/portal_request.*.
 *
 * Runs a fake xdg-desktop-portal on a private session bus (GTestDBus) that can answer a request
 * before, after, or instead of returning the Request handle, reproducing the race in which a
 * portal restoring a session from a token emits its Response before the method call returns.
 */
#ifdef SUNSHINE_BUILD_PORTAL
  #include "../../../tests_common.h"

  #include <atomic>
  #include <chrono>
  #include <cstdlib>
  #include <future>
  #include <optional>
  #include <src/platform/linux/portal_request.h>
  #include <string>
  #include <thread>

namespace {
  using namespace std::chrono_literals;

  constexpr const char *PORTAL_PATH = "/org/freedesktop/portal/desktop";
  constexpr const char *FAKE_IFACE = "org.zenith.test.FakePortal";
  constexpr const char *LEGACY_PATH = "/org/freedesktop/portal/desktop/request/legacy/handle";
  constexpr const char *FAKE_XML =
    "<node>"
    "  <interface name='org.zenith.test.FakePortal'>"
    "    <method name='Request'>"
    "      <arg type='a{sv}' name='options' direction='in'/>"
    "      <arg type='o' name='handle' direction='out'/>"
    "    </method>"
    "  </interface>"
    "</node>";

  /**
   * @brief How the fake portal answers a request.
   */
  enum class mode_e {
    early,  ///< Emit Response, then return the handle: the race.
    early_twice,  ///< Emit two Responses, then return the handle.
    late,  ///< Return the handle, then emit Response.
    never,  ///< Return the handle and never answer.
    legacy_path,  ///< Return a handle unrelated to the token and answer on it later.
  };

  /**
   * @brief A fake portal owning org.freedesktop.portal.Desktop, served from its own thread.
   */
  class fake_portal_t {
  public:
    fake_portal_t(const std::string &address, std::atomic<mode_e> &mode):
        mode_ {mode} {
      std::promise<bool> ready;
      auto started = ready.get_future();
      thread_ = std::thread([this, address, &ready]() {
        run(address, ready);
      });
      ok_ = started.get();
    }

    ~fake_portal_t() {
      if (ok_) {
        // Queued on the service context, so it cannot be lost if the loop has not started yet.
        g_main_context_invoke(ctx_, on_quit, loop_);
      }
      thread_.join();
      g_main_loop_unref(loop_);
      g_main_context_unref(ctx_);
    }

    bool ok() const {
      return ok_;
    }

  private:
    static void emit_response(GDBusConnection *conn, const gchar *destination, const std::string &path, guint32 code) {
      GVariantBuilder results;
      g_variant_builder_init(&results, G_VARIANT_TYPE("a{sv}"));
      g_variant_builder_add(&results, "{sv}", "answered_on", g_variant_new_string(path.c_str()));
      g_dbus_connection_emit_signal(conn, destination, path.c_str(), "org.freedesktop.portal.Request", "Response", g_variant_new("(u@a{sv})", code, g_variant_builder_end(&results)), nullptr);
      g_dbus_connection_flush_sync(conn, nullptr, nullptr);
    }

    static void on_call(GDBusConnection *conn, const gchar *sender, const gchar *, const gchar *, const gchar *, GVariant *parameters, GDBusMethodInvocation *invocation, gpointer user_data) {
      auto *self = static_cast<fake_portal_t *>(user_data);
      g_autoptr(GVariant) options = g_variant_get_child_value(parameters, 0);
      const gchar *token = nullptr;
      g_variant_lookup(options, "handle_token", "&s", &token);
      const auto path = portal::request_path(sender, token ? token : "");

      switch (self->mode_.load()) {
        case mode_e::early_twice:
          emit_response(conn, sender, path, 0);
          [[fallthrough]];
        case mode_e::early:
          emit_response(conn, sender, path, 0);
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", path.c_str()));
          break;
        case mode_e::late:
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", path.c_str()));
          g_dbus_connection_flush_sync(conn, nullptr, nullptr);
          emit_response(conn, sender, path, 0);
          break;
        case mode_e::never:
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", path.c_str()));
          break;
        case mode_e::legacy_path:
          g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", LEGACY_PATH));
          self->pending_sender_ = sender;
          {
            GSource *timer = g_timeout_source_new(100);
            g_source_set_callback(timer, on_legacy_answer, self, nullptr);
            g_source_attach(timer, self->ctx_);
            g_source_unref(timer);
          }
          break;
      }
    }

    static gboolean on_quit(gpointer user_data) {
      g_main_loop_quit(static_cast<GMainLoop *>(user_data));
      return G_SOURCE_REMOVE;
    }

    static gboolean on_legacy_answer(gpointer user_data) {
      auto *self = static_cast<fake_portal_t *>(user_data);
      emit_response(self->conn_, self->pending_sender_.c_str(), LEGACY_PATH, 0);
      return G_SOURCE_REMOVE;
    }

    void run(const std::string &address, std::promise<bool> &ready) {
      g_main_context_push_thread_default(ctx_);

      bool ok = false;
      conn_ = g_dbus_connection_new_for_address_sync(address.c_str(), static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION), nullptr, nullptr, nullptr);
      if (conn_) {
        g_autoptr(GVariant) owned = g_dbus_connection_call_sync(conn_, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", portal::PORTAL_BUS_NAME, 4u), G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr);
        g_autoptr(GDBusNodeInfo) info = g_dbus_node_info_new_for_xml(FAKE_XML, nullptr);
        static const GDBusInterfaceVTable vtable {on_call, nullptr, nullptr, {}};
        const guint registration = info ? g_dbus_connection_register_object(conn_, PORTAL_PATH, info->interfaces[0], &vtable, this, nullptr, nullptr) : 0;
        guint32 reply = 0;
        if (owned) {
          g_variant_get(owned, "(u)", &reply);
        }
        ok = reply == 1 && registration != 0;
      }
      ready.set_value(ok);
      if (ok) {
        g_main_loop_run(loop_);
      }

      if (conn_) {
        g_dbus_connection_close_sync(conn_, nullptr, nullptr);
        g_clear_object(&conn_);
      }
      g_main_context_pop_thread_default(ctx_);
    }

    std::atomic<mode_e> &mode_;
    GMainContext *ctx_ = g_main_context_new();
    GMainLoop *loop_ = g_main_loop_new(ctx_, FALSE);
    std::thread thread_;
    GDBusConnection *conn_ = nullptr;
    std::string pending_sender_;
    bool ok_ = false;
  };

  /**
   * @brief Private session bus with a fake portal and a client connection.
   */
  class PortalRequestTest: public ::testing::Test {
  protected:
    void SetUp() override {
      g_autofree gchar *daemon = g_find_program_in_path("dbus-daemon");
      if (!daemon) {
        GTEST_SKIP() << "dbus-daemon is not installed";
      }
      // g_test_dbus_up() overwrites DBUS_SESSION_BUS_ADDRESS; keep the real one for later tests.
      if (const char *previous = std::getenv("DBUS_SESSION_BUS_ADDRESS")) {
        saved_address_ = previous;
      }
      bus_ = g_test_dbus_new(G_TEST_DBUS_NONE);
      g_test_dbus_up(bus_);
      const std::string address = g_test_dbus_get_bus_address(bus_);

      portal_.emplace(address, mode_);
      ASSERT_TRUE(portal_->ok()) << "fake portal could not claim its bus name";

      client_ = g_dbus_connection_new_for_address_sync(address.c_str(), static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION), nullptr, nullptr, nullptr);
      ASSERT_NE(client_, nullptr);
    }

    void TearDown() override {
      if (client_) {
        g_dbus_connection_close_sync(client_, nullptr, nullptr);
        g_clear_object(&client_);
      }
      portal_.reset();
      if (bus_) {
        g_test_dbus_down(bus_);
        g_clear_object(&bus_);
        if (saved_address_) {
          g_setenv("DBUS_SESSION_BUS_ADDRESS", saved_address_->c_str(), TRUE);
        }
      }
    }

    /**
     * @brief Call the fake portal the way portalgrab calls the real one.
     */
    std::string call(portal::request_t &request) {
      GVariantBuilder options;
      g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
      g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(request.token().c_str()));
      g_autoptr(GVariant) reply = g_dbus_connection_call_sync(client_, portal::PORTAL_BUS_NAME, PORTAL_PATH, FAKE_IFACE, "Request", g_variant_new("(a{sv})", &options), G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr);
      if (!reply) {
        return {};
      }
      const gchar *handle = nullptr;
      g_variant_get(reply, "(&o)", &handle);
      return handle;
    }

    static std::string answered_on(GVariant *response) {
      guint32 code = 1;
      g_autoptr(GVariant) results = nullptr;
      g_variant_get(response, "(u@a{sv})", &code, &results);
      const gchar *path = nullptr;
      g_variant_lookup(results, "answered_on", "&s", &path);
      return code == 0 && path ? path : "";
    }

    std::atomic<mode_e> mode_ {mode_e::early};
    GTestDBus *bus_ = nullptr;
    GDBusConnection *client_ = nullptr;
    std::optional<fake_portal_t> portal_;
    std::optional<std::string> saved_address_;
  };
}  // namespace

TEST(PortalRequestPathTest, SenderComponentDropsColonAndReplacesDots) {
  EXPECT_EQ(portal::sender_path_component(":1.42"), "1_42");
  EXPECT_EQ(portal::sender_path_component("1.42.7"), "1_42_7");
}

TEST(PortalRequestPathTest, RequestPathFollowsPortalSpec) {
  EXPECT_EQ(portal::request_path(":1.801", "zenith3"), "/org/freedesktop/portal/desktop/request/1_801/zenith3");
}

TEST(PortalMainContextTest, IsThreadDefaultOnlyWhileAlive) {
  GMainContext *before = g_main_context_get_thread_default();
  {
    portal::main_context_t context;
    EXPECT_NE(context.get(), nullptr);
    EXPECT_EQ(g_main_context_get_thread_default(), context.get());
  }
  EXPECT_EQ(g_main_context_get_thread_default(), before);
}

TEST_F(PortalRequestTest, TokensAreUniqueAndPathMatchesConnection) {
  portal::main_context_t context;
  portal::request_t first(client_, context.get());
  portal::request_t second(client_, context.get());
  EXPECT_NE(first.token(), second.token());
  EXPECT_EQ(first.path(), portal::request_path(g_dbus_connection_get_unique_name(client_), first.token()));
}

TEST_F(PortalRequestTest, ResponseBeforeReplyIsNotLost) {
  mode_ = mode_e::early;
  portal::main_context_t context;
  portal::request_t request(client_, context.get());
  const auto handle = call(request);
  ASSERT_EQ(handle, request.path());
  request.track(handle);

  g_autoptr(GVariant) response = request.wait(2s);
  ASSERT_NE(response, nullptr) << "a Response emitted before the method returned was dropped";
  EXPECT_EQ(answered_on(response), request.path());
}

TEST_F(PortalRequestTest, ResponseAfterReplyIsReceived) {
  mode_ = mode_e::late;
  portal::main_context_t context;
  portal::request_t request(client_, context.get());
  request.track(call(request));

  g_autoptr(GVariant) response = request.wait(2s);
  ASSERT_NE(response, nullptr);
  EXPECT_EQ(answered_on(response), request.path());
}

TEST_F(PortalRequestTest, LegacyHandlePathIsFollowed) {
  mode_ = mode_e::legacy_path;
  portal::main_context_t context;
  portal::request_t request(client_, context.get());
  const auto handle = call(request);
  ASSERT_EQ(handle, LEGACY_PATH);
  request.track(handle);
  EXPECT_EQ(request.path(), LEGACY_PATH);

  g_autoptr(GVariant) response = request.wait(2s);
  ASSERT_NE(response, nullptr);
  EXPECT_EQ(answered_on(response), LEGACY_PATH);
}

TEST_F(PortalRequestTest, TrackIgnoresEmptyPath) {
  portal::main_context_t context;
  portal::request_t request(client_, context.get());
  const auto expected = request.path();
  request.track("");
  EXPECT_EQ(request.path(), expected);
}

TEST_F(PortalRequestTest, UnansweredRequestTimesOut) {
  mode_ = mode_e::never;
  portal::main_context_t context;
  portal::request_t request(client_, context.get());
  request.track(call(request));

  const auto start = std::chrono::steady_clock::now();
  g_autoptr(GVariant) response = request.wait(150ms);
  EXPECT_EQ(response, nullptr);
  EXPECT_GE(std::chrono::steady_clock::now() - start, 150ms);
}

TEST_F(PortalRequestTest, FirstOfDuplicateResponsesIsKeptAndUncollectedOneIsReleased) {
  mode_ = mode_e::early_twice;
  portal::main_context_t context;
  {
    portal::request_t request(client_, context.get());
    request.track(call(request));
    // Dispatch both Responses without anyone waiting: the first is kept, the second ignored.
    while (g_main_context_iteration(context.get(), FALSE)) {}
    g_autoptr(GVariant) response = request.wait(0ms);
    ASSERT_NE(response, nullptr);
    EXPECT_EQ(answered_on(response), request.path());
  }
  {
    // A request destroyed with an uncollected Response must release it.
    portal::request_t request(client_, context.get());
    request.track(call(request));
    while (g_main_context_iteration(context.get(), FALSE)) {}
  }
}

TEST_F(PortalRequestTest, WaitWorksWhileAnotherThreadOwnsTheDefaultContext) {
  mode_ = mode_e::late;
  // Stand-in for the Qt system tray, which owns the global default context on the main thread.
  std::promise<void> owned;
  std::promise<void> release;
  std::thread owner([&owned, released = release.get_future()]() mutable {
    g_main_context_acquire(g_main_context_default());
    owned.set_value();
    released.wait();
    g_main_context_release(g_main_context_default());
  });
  owned.get_future().wait();

  {
    portal::main_context_t context;
    portal::request_t request(client_, context.get());
    request.track(call(request));
    g_autoptr(GVariant) response = request.wait(2s);
    EXPECT_NE(response, nullptr) << "portal wait was starved by the default-context owner";
  }

  release.set_value();
  owner.join();
}
#endif
