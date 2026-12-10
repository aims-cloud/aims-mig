#ifndef PLATFORM_H_
#define PLATFORM_H_

#include <stdint.h>

#include <string>
#include <vector>

typedef uint64_t ProcessToken;

struct ProcessExitInfo {
  ProcessToken token;
  bool success;
  int exit_code;
};

std::string platform_generate_uuid();
std::string platform_timestamp_suffix();
std::string platform_zconverter_root();
std::string platform_hostname();
std::vector<std::string> platform_ip_addresses();
std::string platform_normalize_process_output(const std::string& raw_output);

bool platform_file_exists(const std::string& path);
bool platform_ensure_dir(const std::string& dir);
bool platform_move_file(const std::string& from, const std::string& to);
bool platform_remove_file(const std::string& path);
bool platform_download_file(const std::string& url, const std::string& path);
bool platform_http_post_json(const std::string& url, const std::string& payload);
bool platform_http_post_json_status(const std::string& url,
                                    const std::string& payload,
                                    int* status_code_out);
bool platform_sha256sum_file(const std::string& path, std::string* hash_out);
bool platform_set_executable(const std::string& path);

bool platform_spawn_process(const std::string& executable,
                            const std::vector<std::string>& run_args,
                            ProcessToken* token_out);
bool platform_try_read_process_output(ProcessToken token,
                                      std::string* chunk_out,
                                      bool* stream_closed);
bool platform_try_wait_process(ProcessExitInfo* exit_info);
bool platform_release_process(ProcessToken token);
bool platform_terminate_process(ProcessToken token);

#endif  // PLATFORM_H_
