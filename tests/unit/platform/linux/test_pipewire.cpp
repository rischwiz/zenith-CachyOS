/**
 * @file tests/unit/platform/linux/test_pipewire.cpp
 * @brief Test the PipeWire remote fd ownership in src/platform/linux/pipewire.cpp.
 *
 * pw_context_connect_fd() takes ownership of the fd it is given and closes it on disconnect or
 * error. pipewire_t used to close it again in its destructor (and the portal's dbus_t a third
 * time), which closes whatever has reused the number in the meantime.
 */
#ifdef SUNSHINE_BUILD_PIPEWIRE_MIC
  #include "../../../tests_common.h"

  #include <array>
  #include <chrono>
  #include <cstdlib>
  #include <cstring>
  #include <fcntl.h>
  #include <memory>
  #include <new>
  #include <optional>
  #include <src/platform/linux/pipewire.cpp>
  #include <string>
  #include <sys/socket.h>
  #include <thread>
  #include <unistd.h>

namespace {
  using namespace std::chrono_literals;

  bool fd_is_open(int fd) {
    return fcntl(fd, F_GETFD) != -1;
  }

  /**
   * @brief Whether a PipeWire context can be created here; it needs client.conf from the
   * pipewire package, which a build container may not have.
   */
  bool context_available() {
    pw_main_loop *loop = pw_main_loop_new(nullptr);
    pw_context *context = loop ? pw_context_new(pw_main_loop_get_loop(loop), nullptr, 0) : nullptr;
    const bool available = context != nullptr;
    if (context) {
      pw_context_destroy(context);
    }
    if (loop) {
      pw_main_loop_destroy(loop);
    }
    return available;
  }

  /**
   * @brief Points PipeWire at a config directory that does not exist, so no context can be
   * created, and restores the previous setting afterwards.
   */
  class missing_config_t {
  public:
    /**
     * @brief Point PIPEWIRE_CONFIG_DIR at a missing directory.
     */
    missing_config_t() {
      if (const char *previous = std::getenv("PIPEWIRE_CONFIG_DIR")) {
        saved_ = previous;
      }
      setenv("PIPEWIRE_CONFIG_DIR", "/nonexistent/zenith-test", 1);
    }

    /**
     * @brief Restore PIPEWIRE_CONFIG_DIR.
     */
    ~missing_config_t() {
      if (saved_) {
        setenv("PIPEWIRE_CONFIG_DIR", saved_->c_str(), 1);
      } else {
        unsetenv("PIPEWIRE_CONFIG_DIR");
      }
    }

    /**
     * @brief Deleted: the object owns an environment change.
     */
    missing_config_t(const missing_config_t &) = delete;

    /**
     * @brief Deleted: the object owns an environment change.
     *
     * @return Never returns.
     */
    missing_config_t &operator=(const missing_config_t &) = delete;

  private:
    std::optional<std::string> saved_;
  };

  /**
   * @brief PipeWire initialised once for the tests.
   */
  class PipewireFdTest: public ::testing::Test {
  protected:
    static void SetUpTestSuite() {
      pw_init(nullptr, nullptr);
    }
  };
}  // namespace

TEST_F(PipewireFdTest, DestroyedWithoutInitReleasesNothing) {
  // Build over dirty memory, as a heap reuse would: nothing may depend on it being zeroed.
  alignas(pipewire::pipewire_t) std::array<unsigned char, sizeof(pipewire::pipewire_t)> storage {};
  std::memset(storage.data(), 0x5a, storage.size());
  auto *pw = new (storage.data()) pipewire::pipewire_t();

  int sentinel = open("/dev/null", O_RDONLY | O_CLOEXEC);
  ASSERT_GE(sentinel, 0);
  pw->~pipewire_t();

  EXPECT_TRUE(fd_is_open(sentinel)) << "~pipewire_t closed an fd it was never given";
  close(sentinel);
}

TEST_F(PipewireFdTest, InitClosesTheFdWhenNoContextCanBeCreated) {
  std::array<int, 2> ends {-1, -1};
  ASSERT_EQ(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, ends.data()), 0);

  auto pw = std::make_unique<pipewire::pipewire_t>();
  {
    missing_config_t no_config;
    ASSERT_NE(pw->init(ends[0], PW_ID_ANY, SPA_ID_INVALID, std::make_shared<pipewire::shared_state_t>()), 0);
  }
  // The fd never reached PipeWire, so init() had to close it.
  EXPECT_FALSE(fd_is_open(ends[0])) << "init() leaked the fd it took ownership of";

  // init() must also have released the thread loop lock: stopping the loop would hang otherwise.
  pw.reset();
  close(ends[1]);
}

TEST_F(PipewireFdTest, RemoteFdIsClosedByPipeWireOnly) {
  if (!context_available()) {
    GTEST_SKIP() << "no PipeWire client.conf here (the pipewire package is not installed)";
  }
  std::array<int, 2> ends {-1, -1};
  ASSERT_EQ(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, ends.data()), 0);
  const int remote = ends[0];

  auto pw = std::make_unique<pipewire::pipewire_t>();
  ASSERT_EQ(pw->init(remote, PW_ID_ANY, SPA_ID_INVALID, std::make_shared<pipewire::shared_state_t>()), 0);

  // The "daemon" hangs up: PipeWire sees the error and closes the fd it now owns.
  close(ends[1]);
  for (auto waited = 0ms; fd_is_open(remote) && waited < 5s; waited += 10ms) {
    std::this_thread::sleep_for(10ms);
  }
  ASSERT_FALSE(fd_is_open(remote)) << "PipeWire did not close the remote fd after the hang-up";

  // Reuse the number, as any open() elsewhere in the process could.
  int sentinel = open("/dev/null", O_RDONLY | O_CLOEXEC);
  if (sentinel != remote) {
    close(sentinel);
    GTEST_SKIP() << "the freed fd number was not reused; cannot observe a second close";
  }

  pw.reset();

  EXPECT_TRUE(fd_is_open(sentinel)) << "~pipewire_t closed the fd number again after PipeWire had";
  close(sentinel);
}
#endif
