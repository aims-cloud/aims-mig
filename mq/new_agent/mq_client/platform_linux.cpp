#include "platform.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <ctime>
#include <fstream>
#include <map>
#include <string>
#include <vector>

namespace {

struct ProcessEntry {
  pid_t pid;
  int output_fd;
};

std::string trim(std::string s) {
  while (!s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ' || s.back() == '\t')) {
    s.pop_back();
  }
  std::size_t i = 0;
  while (i < s.size() && (s[i] == ' ' || s[i] == '\t')) {
    ++i;
  }
  return s.substr(i);
}

std::string lowercase(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), ::tolower);
  return s;
}

std::string shell_quote(const std::string& s) {
  std::string out = "'";
  for (std::size_t i = 0; i < s.size(); ++i) {
    if (s[i] == '\'') {
      out += "'\\''";
    } else {
      out += s[i];
    }
  }
  out += "'";
  return out;
}

std::string join_args(const std::vector<std::string>& parts) {
  std::string out;
  for (std::size_t i = 0; i < parts.size(); ++i) {
    if (parts[i].empty()) {
      continue;
    }
    if (!out.empty()) {
      out += ' ';
    }
    out += parts[i];
  }
  return out;
}

bool run_command_capture(const std::string& cmd, std::string* output) {
  if (output == NULL) {
    return false;
  }
  output->clear();

  FILE* pipe = popen(cmd.c_str(), "r");
  if (pipe == NULL) {
    return false;
  }

  std::array<char, 512> buf;
  while (fgets(buf.data(), static_cast<int>(buf.size()), pipe) != NULL) {
    *output += buf.data();
  }

  return pclose(pipe) == 0;
}

bool run_command_ok(const std::string& cmd) {
  return ::system(cmd.c_str()) == 0;
}

std::map<ProcessToken, ProcessEntry> g_processes;
std::map<pid_t, ProcessToken> g_pid_to_token;

}  // namespace

std::string platform_generate_uuid() {
  std::ifstream f("/proc/sys/kernel/random/uuid");
  std::string uuid;
  if (f.good()) {
    std::getline(f, uuid);
    uuid = trim(uuid);
    if (!uuid.empty()) {
      return uuid;
    }
  }

  std::srand(static_cast<unsigned>(std::time(NULL)));
  return std::string("agent-") + std::to_string(std::time(NULL)) + "-" + std::to_string(std::rand());
}

std::string platform_timestamp_suffix() {
  const std::time_t now = std::time(NULL);
  struct tm tm_now;
  localtime_r(&now, &tm_now);

  char buf[32];
  std::strftime(buf, sizeof(buf), "%Y%m%d%H%M%S", &tm_now);
  return std::string(buf);
}

std::string platform_zconverter_root() {
  return "/opt/zconverter";
}

std::string platform_hostname() {
  char buf[256];
  if (gethostname(buf, sizeof(buf)) != 0) {
    return std::string();
  }
  buf[sizeof(buf) - 1] = '\0';
  return std::string(buf);
}

std::vector<std::string> platform_ip_addresses() {
  std::vector<std::string> result;
  struct ifaddrs* ifaddr = NULL;
  if (getifaddrs(&ifaddr) != 0 || ifaddr == NULL) {
    return result;
  }

  for (struct ifaddrs* ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
    if (ifa->ifa_addr == NULL || ifa->ifa_addr->sa_family != AF_INET) {
      continue;
    }
    if ((ifa->ifa_flags & IFF_LOOPBACK) != 0) {
      continue;
    }

    char buf[INET_ADDRSTRLEN];
    const struct sockaddr_in* sa = reinterpret_cast<const struct sockaddr_in*>(ifa->ifa_addr);
    if (inet_ntop(AF_INET, &sa->sin_addr, buf, sizeof(buf)) == NULL) {
      continue;
    }

    const std::string ip = buf;
    if (std::find(result.begin(), result.end(), ip) == result.end()) {
      result.push_back(ip);
    }
  }

  freeifaddrs(ifaddr);
  return result;
}

std::string platform_normalize_process_output(const std::string& raw_output) {
  return raw_output;
}

bool platform_file_exists(const std::string& path) {
  struct stat st;
  return ::stat(path.c_str(), &st) == 0;
}

bool platform_ensure_dir(const std::string& dir) {
  if (dir.empty()) {
    return false;
  }
  return run_command_ok("mkdir -p " + shell_quote(dir));
}

bool platform_move_file(const std::string& from, const std::string& to) {
  return run_command_ok("mv -f " + shell_quote(from) + " " + shell_quote(to));
}

bool platform_remove_file(const std::string& path) {
  return run_command_ok("rm -f " + shell_quote(path));
}

bool platform_download_file(const std::string& url, const std::string& path) {
  return run_command_ok("curl -fL " + shell_quote(url) + " -o " + shell_quote(path));
}

bool platform_http_post_json(const std::string& url, const std::string& payload) {
  int status_code = 0;
  return platform_http_post_json_status(url, payload, &status_code);
}

bool platform_http_post_json_status(const std::string& url,
                                    const std::string& payload,
                                    int* status_code_out) {
  if (status_code_out == NULL) {
    return false;
  }
  const std::string cmd =
      "curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' "
      "-d " + shell_quote(payload) + " " + shell_quote(url);

  std::string output;
  if (!run_command_capture(cmd, &output)) {
    return false;
  }

  output = trim(output);
  if (output.size() != 3) {
    return false;
  }
  *status_code_out = std::atoi(output.c_str());
  return (*status_code_out >= 200 && *status_code_out < 300);
}

bool platform_sha256sum_file(const std::string& path, std::string* hash_out) {
  if (hash_out == NULL) {
    return false;
  }

  std::string output;
  if (!run_command_capture("sha256sum " + shell_quote(path) + " 2>/dev/null", &output)) {
    return false;
  }

  output = trim(output);
  const std::size_t sp = output.find(' ');
  if (sp == std::string::npos) {
    return false;
  }

  *hash_out = lowercase(output.substr(0, sp));
  return true;
}

bool platform_set_executable(const std::string& path) {
  return run_command_ok("chmod 755 " + shell_quote(path));
}

bool platform_spawn_process(const std::string& executable,
                            const std::vector<std::string>& run_args,
                            ProcessToken* token_out) {
  if (token_out == NULL) {
    return false;
  }

  std::string command = shell_quote(executable);
  const std::string args = join_args(run_args);
  if (!args.empty()) {
    command += " " + args;
  }

  int pipefd[2];
  if (pipe(pipefd) != 0) {
    return false;
  }

  pid_t pid = fork();
  if (pid < 0) {
    close(pipefd[0]);
    close(pipefd[1]);
    return false;
  }

  if (pid == 0) {
    close(pipefd[0]);
    dup2(pipefd[1], STDOUT_FILENO);
    dup2(pipefd[1], STDERR_FILENO);
    close(pipefd[1]);
    execl("/bin/sh", "sh", "-c", command.c_str(), static_cast<char*>(NULL));
    _exit(127);
  }

  close(pipefd[1]);
  int flags = fcntl(pipefd[0], F_GETFL, 0);
  if (flags >= 0) {
    fcntl(pipefd[0], F_SETFL, flags | O_NONBLOCK);
  }

  ProcessToken token = static_cast<ProcessToken>(pid);
  ProcessEntry entry;
  entry.pid = pid;
  entry.output_fd = pipefd[0];
  g_processes[token] = entry;
  g_pid_to_token[pid] = token;
  *token_out = token;
  return true;
}

bool platform_try_read_process_output(ProcessToken token,
                                      std::string* chunk_out,
                                      bool* stream_closed) {
  if (chunk_out == NULL || stream_closed == NULL) {
    return false;
  }
  chunk_out->clear();
  *stream_closed = false;

  std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.find(token);
  if (it == g_processes.end()) {
    *stream_closed = true;
    return false;
  }
  if (it->second.output_fd < 0) {
    *stream_closed = true;
    return true;
  }

  char buffer[65536];
  for (;;) {
    ssize_t n = read(it->second.output_fd, buffer, sizeof(buffer));
    if (n > 0) {
      chunk_out->append(buffer, static_cast<std::size_t>(n));
      continue;
    }
    if (n == 0) {
      close(it->second.output_fd);
      it->second.output_fd = -1;
      *stream_closed = true;
      return true;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      return true;
    }
    close(it->second.output_fd);
    it->second.output_fd = -1;
    *stream_closed = true;
    return false;
  }
}

bool platform_try_wait_process(ProcessExitInfo* exit_info) {
  if (exit_info == NULL) {
    return false;
  }

  int status = 0;
  pid_t pid = waitpid(-1, &status, WNOHANG);
  if (pid <= 0) {
    return false;
  }

  std::map<pid_t, ProcessToken>::iterator it = g_pid_to_token.find(pid);
  if (it == g_pid_to_token.end()) {
    return false;
  }

  exit_info->token = it->second;
  exit_info->success = WIFEXITED(status) && WEXITSTATUS(status) == 0;
  exit_info->exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;

  g_pid_to_token.erase(it);
  return true;
}

bool platform_release_process(ProcessToken token) {
  std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.find(token);
  if (it == g_processes.end()) {
    return false;
  }
  if (it->second.output_fd >= 0) {
    close(it->second.output_fd);
  }
  g_processes.erase(it);
  return true;
}

bool platform_terminate_process(ProcessToken token) {
  std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.find(token);
  if (it == g_processes.end()) {
    return false;
  }
  return kill(it->second.pid, SIGTERM) == 0;
}
