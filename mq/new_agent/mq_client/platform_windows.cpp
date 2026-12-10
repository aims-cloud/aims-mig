#include "platform.h"

#define _WIN32_WINNT 0x0600

#include <ctype.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <windows.h>
#include <winhttp.h>
#include <wincrypt.h>
#include <urlmon.h>
#include <rpc.h>

#include <algorithm>
#include <cstdlib>
#include <cstdio>
#include <ctime>
#include <map>
#include <string>
#include <vector>

#pragma comment(lib, "winhttp.lib")
#pragma comment(lib, "iphlpapi.lib")
#pragma comment(lib, "ws2_32.lib")

namespace {

struct ProcessEntry {
  DWORD pid;
  HANDLE process_handle;
  HANDLE output_read;
};

std::map<ProcessToken, ProcessEntry> g_processes;
ProcessToken g_next_token = 1;

std::string lowercase(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), ::tolower);
  return s;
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

std::string quote_cmd_arg(const std::string& s) {
  std::string out = "\"";
  for (std::size_t i = 0; i < s.size(); ++i) {
    if (s[i] == '"') {
      out += "\\\"";
    } else {
      out += s[i];
    }
  }
  out += "\"";
  return out;
}

std::string file_extension(std::string path) {
  const std::size_t pos = path.find_last_of('.');
  if (pos == std::string::npos) {
    return std::string();
  }
  return lowercase(path.substr(pos));
}

bool create_directory_recursive(const std::string& dir) {
  if (dir.empty()) {
    return false;
  }

  DWORD attrs = GetFileAttributesA(dir.c_str());
  if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY)) {
    return true;
  }

  std::string current;
  for (std::size_t i = 0; i < dir.size(); ++i) {
    current += dir[i];
    if (dir[i] == '\\' || dir[i] == '/') {
      if (current.size() <= 3 && current[1] == ':') {
        continue;
      }
      if (!current.empty()) {
        CreateDirectoryA(current.c_str(), NULL);
      }
    }
  }

  if (!CreateDirectoryA(dir.c_str(), NULL)) {
    DWORD err = GetLastError();
    return err == ERROR_ALREADY_EXISTS;
  }
  return true;
}

}  // namespace

std::string platform_generate_uuid() {
  UUID uuid;
  if (UuidCreate(&uuid) == RPC_S_OK || UuidCreate(&uuid) == RPC_S_UUID_LOCAL_ONLY) {
    RPC_CSTR raw = NULL;
    if (UuidToStringA(&uuid, &raw) == RPC_S_OK && raw != NULL) {
      std::string out(reinterpret_cast<char*>(raw));
      RpcStringFreeA(&raw);
      return out;
    }
  }

  std::srand(static_cast<unsigned>(std::time(NULL)));
  return std::string("agent-") + std::to_string(std::time(NULL)) + "-" + std::to_string(std::rand());
}

std::string platform_timestamp_suffix() {
  const std::time_t now = std::time(NULL);
  struct tm tm_now;
  localtime_s(&tm_now, &now);

  char buf[32];
  std::strftime(buf, sizeof(buf), "%Y%m%d%H%M%S", &tm_now);
  return std::string(buf);
}

std::string platform_zconverter_root() {
  return "C:\\zconverter";
}

std::string platform_hostname() {
  char buf[256];
  DWORD size = sizeof(buf);
  if (!GetComputerNameA(buf, &size)) {
    return std::string();
  }
  return std::string(buf, size);
}

std::vector<std::string> platform_ip_addresses() {
  std::vector<std::string> result;
  ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
  ULONG family = AF_INET;
  ULONG buffer_size = 16384;
  std::vector<unsigned char> buffer(buffer_size);
  IP_ADAPTER_ADDRESSES* addresses =
      reinterpret_cast<IP_ADAPTER_ADDRESSES*>(&buffer[0]);

  ULONG rc = GetAdaptersAddresses(family, flags, NULL, addresses, &buffer_size);
  if (rc == ERROR_BUFFER_OVERFLOW) {
    buffer.resize(buffer_size);
    addresses = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(&buffer[0]);
    rc = GetAdaptersAddresses(family, flags, NULL, addresses, &buffer_size);
  }
  if (rc != NO_ERROR) {
    return result;
  }

  for (IP_ADAPTER_ADDRESSES* adapter = addresses; adapter != NULL; adapter = adapter->Next) {
    for (IP_ADAPTER_UNICAST_ADDRESS* ua = adapter->FirstUnicastAddress; ua != NULL; ua = ua->Next) {
      if (ua->Address.lpSockaddr == NULL || ua->Address.lpSockaddr->sa_family != AF_INET) {
        continue;
      }

      char buf[INET_ADDRSTRLEN];
      const sockaddr_in* sa = reinterpret_cast<const sockaddr_in*>(ua->Address.lpSockaddr);
      if (InetNtopA(AF_INET, const_cast<IN_ADDR*>(&sa->sin_addr), buf, sizeof(buf)) == NULL) {
        continue;
      }

      const std::string ip = buf;
      if (ip == "127.0.0.1") {
        continue;
      }
      if (std::find(result.begin(), result.end(), ip) == result.end()) {
        result.push_back(ip);
      }
    }
  }

  return result;
}

std::string platform_normalize_process_output(const std::string& raw_output) {
  if (raw_output.empty()) {
    return raw_output;
  }

  const UINT code_page = GetOEMCP();
  const int wide_len = MultiByteToWideChar(code_page, 0, raw_output.data(), static_cast<int>(raw_output.size()), NULL, 0);
  if (wide_len <= 0) {
    return raw_output;
  }

  std::vector<wchar_t> wide(static_cast<std::size_t>(wide_len));
  if (MultiByteToWideChar(code_page, 0, raw_output.data(), static_cast<int>(raw_output.size()), &wide[0], wide_len) <= 0) {
    return raw_output;
  }

  const int utf8_len = WideCharToMultiByte(CP_UTF8, 0, &wide[0], wide_len, NULL, 0, NULL, NULL);
  if (utf8_len <= 0) {
    return raw_output;
  }

  std::string utf8(static_cast<std::size_t>(utf8_len), '\0');
  if (WideCharToMultiByte(CP_UTF8, 0, &wide[0], wide_len, &utf8[0], utf8_len, NULL, NULL) <= 0) {
    return raw_output;
  }
  return utf8;
}

bool platform_file_exists(const std::string& path) {
  DWORD attrs = GetFileAttributesA(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES;
}

bool platform_ensure_dir(const std::string& dir) {
  return create_directory_recursive(dir);
}

bool platform_move_file(const std::string& from, const std::string& to) {
  return MoveFileExA(from.c_str(), to.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED) != 0;
}

bool platform_remove_file(const std::string& path) {
  if (!DeleteFileA(path.c_str())) {
    DWORD err = GetLastError();
    return err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND;
  }
  return true;
}

bool platform_download_file(const std::string& url, const std::string& path) {
  return URLDownloadToFileA(NULL, url.c_str(), path.c_str(), 0, NULL) == S_OK;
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
  int wide_len = MultiByteToWideChar(CP_UTF8, 0, url.c_str(), -1, NULL, 0);
  if (wide_len <= 0) {
    return false;
  }
  std::vector<wchar_t> wide_url(static_cast<std::size_t>(wide_len));
  if (MultiByteToWideChar(CP_UTF8, 0, url.c_str(), -1, &wide_url[0], wide_len) <= 0) {
    return false;
  }

  URL_COMPONENTSW uc;
  ZeroMemory(&uc, sizeof(uc));
  uc.dwStructSize = sizeof(uc);
  uc.dwSchemeLength = static_cast<DWORD>(-1);
  uc.dwHostNameLength = static_cast<DWORD>(-1);
  uc.dwUrlPathLength = static_cast<DWORD>(-1);
  uc.dwExtraInfoLength = static_cast<DWORD>(-1);

  if (!WinHttpCrackUrl(&wide_url[0], 0, 0, &uc)) {
    return false;
  }

  std::wstring host(uc.lpszHostName, uc.dwHostNameLength);
  std::wstring path(uc.lpszUrlPath, uc.dwUrlPathLength);
  if (uc.dwExtraInfoLength > 0) {
    path.append(uc.lpszExtraInfo, uc.dwExtraInfoLength);
  }
  if (path.empty()) {
    path = L"/";
  }

  HINTERNET session = WinHttpOpen(L"mq-agent/1.0", WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                                  WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
  if (session == NULL) {
    return false;
  }

  bool ok = false;
  *status_code_out = 0;
  HINTERNET connect = WinHttpConnect(session, host.c_str(), uc.nPort, 0);
  if (connect != NULL) {
    DWORD flags = (uc.nScheme == INTERNET_SCHEME_HTTPS) ? WINHTTP_FLAG_SECURE : 0;
    HINTERNET request = WinHttpOpenRequest(connect, L"POST", path.c_str(),
                                           NULL, WINHTTP_NO_REFERER,
                                           WINHTTP_DEFAULT_ACCEPT_TYPES, flags);
    if (request != NULL) {
      const wchar_t* headers = L"Content-Type: application/json\r\n";
      if (WinHttpSendRequest(request, headers, static_cast<DWORD>(-1L),
                             const_cast<char*>(payload.data()),
                             static_cast<DWORD>(payload.size()),
                             static_cast<DWORD>(payload.size()), 0) &&
          WinHttpReceiveResponse(request, NULL)) {
        DWORD status_code = 0;
        DWORD status_size = sizeof(status_code);
        if (WinHttpQueryHeaders(request,
                                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                WINHTTP_HEADER_NAME_BY_INDEX,
                                &status_code, &status_size, WINHTTP_NO_HEADER_INDEX)) {
          *status_code_out = static_cast<int>(status_code);
          ok = (status_code >= 200 && status_code < 300);
        }
      }
      WinHttpCloseHandle(request);
    }
    WinHttpCloseHandle(connect);
  }

  WinHttpCloseHandle(session);
  return ok;
}

bool platform_sha256sum_file(const std::string& path, std::string* hash_out) {
  if (hash_out == NULL) {
    return false;
  }

  HANDLE file = CreateFileA(path.c_str(), GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
  if (file == INVALID_HANDLE_VALUE) {
    return false;
  }

  HCRYPTPROV prov = 0;
  HCRYPTHASH hash = 0;
  bool ok = false;

  if (!CryptAcquireContextA(&prov, NULL, NULL, PROV_RSA_AES, CRYPT_VERIFYCONTEXT)) {
    CloseHandle(file);
    return false;
  }

  if (CryptCreateHash(prov, CALG_SHA_256, 0, 0, &hash)) {
    BYTE buffer[4096];
    DWORD read_bytes = 0;
    ok = true;
    while (ReadFile(file, buffer, sizeof(buffer), &read_bytes, NULL) && read_bytes > 0) {
      if (!CryptHashData(hash, buffer, read_bytes, 0)) {
        ok = false;
        break;
      }
    }

    if (ok) {
      BYTE digest[32];
      DWORD digest_len = sizeof(digest);
      if (CryptGetHashParam(hash, HP_HASHVAL, digest, &digest_len, 0)) {
        char hex[65];
        for (DWORD i = 0; i < digest_len; ++i) {
          std::sprintf(hex + (i * 2), "%02x", digest[i]);
        }
        hex[digest_len * 2] = '\0';
        *hash_out = hex;
      } else {
        ok = false;
      }
    }
  }

  if (hash != 0) {
    CryptDestroyHash(hash);
  }
  if (prov != 0) {
    CryptReleaseContext(prov, 0);
  }
  CloseHandle(file);
  return ok;
}

bool platform_set_executable(const std::string& path) {
  (void)path;
  return true;
}

bool platform_spawn_process(const std::string& executable,
                            const std::vector<std::string>& run_args,
                            ProcessToken* token_out) {
  if (token_out == NULL) {
    return false;
  }

  const std::string args = join_args(run_args);
  std::string command;
  const std::string ext = file_extension(executable);
  if (ext == ".bat" || ext == ".cmd") {
    command = "cmd.exe /C " + quote_cmd_arg(executable);
    if (!args.empty()) {
      command += " " + args;
    }
  } else if (ext == ".ps1") {
    command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File " + quote_cmd_arg(executable);
    if (!args.empty()) {
      command += " " + args;
    }
  } else {
    command = quote_cmd_arg(executable);
    if (!args.empty()) {
      command += " " + args;
    }
  }

  SECURITY_ATTRIBUTES sa;
  ZeroMemory(&sa, sizeof(sa));
  sa.nLength = sizeof(sa);
  sa.bInheritHandle = TRUE;

  HANDLE read_pipe = NULL;
  HANDLE write_pipe = NULL;
  if (!CreatePipe(&read_pipe, &write_pipe, &sa, 0)) {
    return false;
  }
  SetHandleInformation(read_pipe, HANDLE_FLAG_INHERIT, 0);

  STARTUPINFOA si;
  PROCESS_INFORMATION pi;
  ZeroMemory(&si, sizeof(si));
  ZeroMemory(&pi, sizeof(pi));
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES;
  si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
  si.hStdOutput = write_pipe;
  si.hStdError = write_pipe;

  std::vector<char> cmdline(command.begin(), command.end());
  cmdline.push_back('\0');

  BOOL created = CreateProcessA(NULL, &cmdline[0], NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi);
  CloseHandle(write_pipe);
  if (!created) {
    CloseHandle(read_pipe);
    return false;
  }

  CloseHandle(pi.hThread);

  ProcessToken token = g_next_token++;
  ProcessEntry entry;
  entry.pid = pi.dwProcessId;
  entry.process_handle = pi.hProcess;
  entry.output_read = read_pipe;
  g_processes[token] = entry;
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
  if (it->second.output_read == NULL) {
    *stream_closed = true;
    return true;
  }

  char buffer[65536];
  for (;;) {
    DWORD available = 0;
    if (!PeekNamedPipe(it->second.output_read, NULL, 0, NULL, &available, NULL)) {
      DWORD err = GetLastError();
      if (err == ERROR_BROKEN_PIPE) {
        CloseHandle(it->second.output_read);
        it->second.output_read = NULL;
        *stream_closed = true;
        return true;
      }
      return false;
    }

    if (available == 0) {
      return true;
    }

    DWORD to_read = available;
    if (to_read > sizeof(buffer)) {
      to_read = sizeof(buffer);
    }

    DWORD read_bytes = 0;
    if (!ReadFile(it->second.output_read, buffer, to_read, &read_bytes, NULL)) {
      DWORD err = GetLastError();
      if (err == ERROR_BROKEN_PIPE) {
        CloseHandle(it->second.output_read);
        it->second.output_read = NULL;
        *stream_closed = true;
        return true;
      }
      return false;
    }

    if (read_bytes == 0) {
      return true;
    }
    chunk_out->append(buffer, static_cast<std::size_t>(read_bytes));
  }
}

bool platform_try_wait_process(ProcessExitInfo* exit_info) {
  if (exit_info == NULL) {
    return false;
  }

  for (std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.begin(); it != g_processes.end(); ++it) {
    if (it->second.process_handle == NULL) {
      continue;
    }
    DWORD wait_result = WaitForSingleObject(it->second.process_handle, 0);
    if (wait_result == WAIT_TIMEOUT) {
      continue;
    }

    DWORD exit_code = 0;
    if (!GetExitCodeProcess(it->second.process_handle, &exit_code)) {
      exit_code = 1;
    }

    exit_info->token = it->first;
    exit_info->success = (exit_code == 0);
    exit_info->exit_code = static_cast<int>(exit_code);

    CloseHandle(it->second.process_handle);
    it->second.process_handle = NULL;
    return true;
  }

  return false;
}

bool platform_release_process(ProcessToken token) {
  std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.find(token);
  if (it == g_processes.end()) {
    return false;
  }
  if (it->second.process_handle != NULL) {
    CloseHandle(it->second.process_handle);
  }
  if (it->second.output_read != NULL) {
    CloseHandle(it->second.output_read);
  }
  g_processes.erase(it);
  return true;
}

bool platform_terminate_process(ProcessToken token) {
  std::map<ProcessToken, ProcessEntry>::iterator it = g_processes.find(token);
  if (it == g_processes.end() || it->second.process_handle == NULL) {
    return false;
  }
  return TerminateProcess(it->second.process_handle, 1) != 0;
}
