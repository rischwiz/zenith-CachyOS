/**
 * @file tests/unit/platform/linux/private_dbus.h
 * @brief A private D-Bus session bus for tests.
 */
#pragma once

#include <cstdlib>
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <optional>
#include <string>

namespace test_dbus {
  /**
   * @brief Runs a private dbus-daemon for the object's lifetime and points
   * DBUS_SESSION_BUS_ADDRESS at it, restoring the previous value afterwards.
   *
   * Used instead of GTestDBus. g_test_dbus_up() forks a watcher process from the multithreaded
   * test binary, and that watcher ends with exit(), which runs Boost.Log's static destructors:
   * they join the asynchronous sink's thread, which does not exist in the forked child, so the
   * watcher hangs forever while holding the test runner's stdout open. Here the daemon is spawned
   * and exec'd straight away, and nothing else is forked.
   *
   * The bus has no service directories, so nothing (a real xdg-desktop-portal in particular) is
   * ever activated on it: a name is owned only if a test claims it.
   */
  class private_bus_t {
  public:
    /**
     * @brief Start the daemon; check ok() for whether it came up.
     */
    private_bus_t() {
      g_autofree gchar *daemon = g_find_program_in_path("dbus-daemon");
      if (!daemon) {
        return;
      }

      dir_ = g_dir_make_tmp("zenith-test-dbus-XXXXXX", nullptr);
      if (!dir_) {
        return;
      }
      config_ = g_build_filename(dir_, "bus.conf", nullptr);
      g_autofree gchar *listen = g_strdup_printf("unix:dir=%s", dir_);
      g_autofree gchar *config = g_strdup_printf(
        "<busconfig>"
        "  <type>session</type>"
        "  <listen>%s</listen>"
        "  <policy context='default'>"
        "    <allow send_destination='*' eavesdrop='true'/>"
        "    <allow eavesdrop='true'/>"
        "    <allow own='*'/>"
        "  </policy>"
        "</busconfig>",
        listen
      );
      if (!g_file_set_contents(config_, config, -1, nullptr)) {
        return;
      }

      g_autofree gchar *config_arg = g_strdup_printf("--config-file=%s", config_);
      const gchar *argv[] = {daemon, config_arg, "--nofork", "--nopidfile", "--print-address=1", nullptr};
      process_ = g_subprocess_newv(argv, G_SUBPROCESS_FLAGS_STDOUT_PIPE, nullptr);
      if (!process_) {
        return;
      }

      // The daemon prints its address once it is listening.
      g_autoptr(GDataInputStream) lines = g_data_input_stream_new(g_subprocess_get_stdout_pipe(process_));
      g_filter_input_stream_set_close_base_stream(G_FILTER_INPUT_STREAM(lines), FALSE);
      g_autofree gchar *line = g_data_input_stream_read_line(lines, nullptr, nullptr, nullptr);
      if (!line || !*line) {
        return;
      }
      address_ = line;

      if (const char *previous = std::getenv("DBUS_SESSION_BUS_ADDRESS")) {
        saved_address_ = previous;
      }
      g_setenv("DBUS_SESSION_BUS_ADDRESS", address_.c_str(), TRUE);
    }

    /**
     * @brief Restore DBUS_SESSION_BUS_ADDRESS, stop the daemon and remove its files.
     */
    ~private_bus_t() {
      if (!address_.empty()) {
        if (saved_address_) {
          g_setenv("DBUS_SESSION_BUS_ADDRESS", saved_address_->c_str(), TRUE);
        } else {
          g_unsetenv("DBUS_SESSION_BUS_ADDRESS");
        }
      }
      if (process_) {
        g_subprocess_force_exit(process_);
        g_subprocess_wait(process_, nullptr, nullptr);
        g_clear_object(&process_);
      }
      g_free(config_);
      if (dir_) {
        // The config and the daemon's socket, which a killed daemon does not remove.
        if (GDir *entries = g_dir_open(dir_, 0, nullptr)) {
          while (const gchar *name = g_dir_read_name(entries)) {
            g_autofree gchar *path = g_build_filename(dir_, name, nullptr);
            g_remove(path);
          }
          g_dir_close(entries);
        }
        g_rmdir(dir_);
        g_free(dir_);
      }
    }

    /**
     * @brief Deleted: the object owns a running daemon.
     */
    private_bus_t(const private_bus_t &) = delete;

    /**
     * @brief Deleted: the object owns a running daemon.
     *
     * @return Never returns.
     */
    private_bus_t &operator=(const private_bus_t &) = delete;

    /**
     * @brief Whether the daemon started.
     *
     * @return true when the bus is up and DBUS_SESSION_BUS_ADDRESS points at it.
     */
    bool ok() const {
      return !address_.empty();
    }

    /**
     * @brief The bus address.
     *
     * @return The address the daemon listens on, empty if it did not start.
     */
    const std::string &address() const {
      return address_;
    }

  private:
    gchar *dir_ = nullptr;  ///< Temporary directory holding the config and the socket; removed with them.
    gchar *config_ = nullptr;  ///< Path of the bus configuration file.
    GSubprocess *process_ = nullptr;  ///< The dbus-daemon process.
    std::string address_;  ///< Bus address, empty until the daemon is listening.
    std::optional<std::string> saved_address_;  ///< DBUS_SESSION_BUS_ADDRESS before the bus came up.
  };
}  // namespace test_dbus
