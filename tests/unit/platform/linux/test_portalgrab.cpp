/**
 * @file tests/unit/platform/linux/test_portalgrab.cpp
 * @brief Test src/platform/linux/portalgrab.cpp.
 *
 * portal_display_names() builds a portal::dbus_t and drops it on every early return. Its PipeWire
 * fd used to start at 0 (make_shared value-initialises it), so dropping it closed stdin. The fd
 * was then reused by whatever opened next, often a close-on-exec descriptor, and every helper
 * Zenith launched started without stdin: wl-clipboard 2.3 aborts on that.
 */
#ifdef SUNSHINE_BUILD_PORTAL
  #include "../../../tests_common.h"
  #include "private_dbus.h"

  #include <fcntl.h>
  #include <optional>
  #include <string>
  #include <sys/stat.h>
  #include <unistd.h>
  #include <vector>

namespace platf {
  std::vector<std::string> portal_display_names();
}

namespace {
  /**
   * @brief Private session bus on which nothing owns the portal name.
   */
  class PortalgrabTest: public ::testing::Test {
  protected:
    void SetUp() override {
      bus_.emplace();
      if (!bus_->ok()) {
        GTEST_SKIP() << "dbus-daemon is not installed or did not start";
      }

      // The test runner may have been started without stdin; give fd 0 something to be.
      if (fcntl(STDIN_FILENO, F_GETFD) == -1) {
        opened_stdin_ = open("/dev/null", O_RDONLY);
        ASSERT_EQ(opened_stdin_, STDIN_FILENO);
      }
    }

    void TearDown() override {
      // Never leave a closed stdin behind for the tests that run after a failure here.
      if (fcntl(STDIN_FILENO, F_GETFD) == -1) {
        open("/dev/null", O_RDONLY);
      } else if (opened_stdin_ == STDIN_FILENO) {
        close(STDIN_FILENO);
      }
      bus_.reset();
    }

    std::optional<test_dbus::private_bus_t> bus_;
    int opened_stdin_ = -1;
  };
}  // namespace

TEST_F(PortalgrabTest, FailedEnumerationLeavesStdinOpen) {
  struct stat before {};
  ASSERT_EQ(fstat(STDIN_FILENO, &before), 0);

  // No portal on this bus: the session cannot be created and the dbus_t is dropped unconnected.
  EXPECT_TRUE(platf::portal_display_names().empty());

  struct stat after {};
  ASSERT_EQ(fstat(STDIN_FILENO, &after), 0) << "portal_display_names() closed stdin";
  EXPECT_EQ(after.st_dev, before.st_dev);
  EXPECT_EQ(after.st_ino, before.st_ino);
}
#endif
