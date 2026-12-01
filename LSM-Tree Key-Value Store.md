# Kế hoạch Triển khai Dự án C++ Systems & Embedded

Tài liệu gồm 2 phần:
1. **Phần 1 (Chi tiết):** Lộ trình kỹ thuật hoàn chỉnh cho **Phương án B — Standalone LSM-Tree Key-Value Store (Redis RESP2)** trên Linux & Windows.
2. **Phần 2 (Handoff Spec):** Bản đặc tả cô đọng cho **Phương án A — Edge-to-Core Time-Series Telemetry Engine (Server + ESP32)**, thiết kế để chuyển tiếp cho một AI khác triển khai chi tiết sau khi hoàn thành Phần 1.

---

# PHẦN 1: KẾ HOẠCH TRIỂN KHAI CHI TIẾT — PHƯƠNG ÁN B
## Standalone LSM-Tree Key-Value Store (Tương thích Redis RESP2)

## 1. Mục tiêu và Tiêu chuẩn Kỹ thuật

Xây dựng từ đầu một persistent Key-Value Storage Engine dựa trên kiến trúc **LSM-Tree** (tương tự lõi LevelDB/RocksDB), cung cấp giao diện mạng chuẩn **Redis RESP2** để giao tiếp trực tiếp với `redis-cli`, các thư viện client chuẩn (`redis-py`, `go-redis`) và đo tải bằng `redis-benchmark`.

### Ràng buộc công cụ & chuẩn ngôn ngữ
*   **Chuẩn ngôn ngữ:** C++20 (biên dịch chuẩn trên GCC 12+, Clang 16+, MSVC 2022 17.8+).
*   **Build System:** CMake 3.25+ sử dụng `CMakePresets.json` (tách riêng profile `debug-asan`, `debug-tsan`, `release-bench`, `fuzz`).
*   **Chính sách xử lý lỗi:** Không dùng C++ exceptions trên hot path (storage & network). Tự xây dựng kiểu `Status` và `Result<T>` (tương tự `std::expected` của C++23) để kiểm soát luồng lỗi tường minh và dễ tái sử dụng sang môi trường Embedded sau này.
*   **Dependencies bên ngoài (giới hạn tối đa):** Chỉ dùng thư viện cho test/benchmark (`GoogleTest`, `Google Benchmark`). Toàn bộ cấu trúc dữ liệu (SkipList, Arena, Bloom Filter, LRU Cache), parser (RESP2), checksum (CRC32C) và lớp mạng đều tự cài đặt.

### Cổng kiểm soát chất lượng bắt buộc (Quality Gates)
Mọi giai đoạn chỉ được coi là hoàn thành khi đạt đồng thời 4 tiêu chí:
1.  **Zero Warnings:** Bật `-Wall -Wextra -Wpedantic -Wconversion -Wshadow -Werror` (GCC/Clang) và `/W4 /WX` (MSVC), kèm `clang-tidy`.
2.  **Sanitizers Clean:** 100% unit test và integration test chạy sạch dưới `AddressSanitizer` (ASan), `UndefinedBehaviorSanitizer` (UBSan) và `ThreadSanitizer` (TSan cho phần đa luồng).
3.  **Deterministic Testing:** Có test tự động cho crash recovery và fuzzing cho mọi lớp đọc dữ liệu nhị phân/mạng.
4.  **Đo đạc thực tế:** Có số liệu benchmark ghi nhận trước và sau mỗi tối ưu hóa.

---

## 2. Kiến trúc Tổng thể và Cấu trúc Thư mục

### Luồng dữ liệu hệ thống

```mermaid
graph LR
    Client[redis-cli / redis-benchmark] -->|TCP + RESP2| Net[Non-Blocking Reactor + RESP2 State Machine]
    Net -->|PUT / DEL| WAL[Append-Only WAL + CRC32C]
    Net -->|PUT / DEL| Mem[Active MemTable: SkipList + Arena]
    Mem -->|Full Threshold| Imm[Immutable MemTable]
    Imm -->|Background Flush| L0[Level 0 SSTable]
    L0 -->|Background Compaction| LN[Level 1..N SSTables]
    Net -->|GET / SCAN| Read[Read Path: Mem -> Imm -> Bloom Filter -> LRU Block Cache -> SSTable]
    WAL -.->|Crash Recovery| Mem
```

### Cấu trúc thư mục dự án

```text
kvstore-lsm/
├── CMakeLists.txt
├── CMakePresets.json
├── .clang-format
├── .clang-tidy
├── include/kvstore/
│   ├── db.hpp                  # Public embedded DB API (Put, Get, Delete, Scan, Snapshot)
│   ├── options.hpp             # Cấu hình MemTable size, sync policy, cache size, limits
│   └── status.hpp              # Status & Result<T>
├── src/
│   ├── common/                 # CRC32C, explicit Little-Endian/Big-Endian codec, Arena, BloomFilter
│   ├── pal/                    # Platform Abstraction Layer (POSIX vs Win32 File I/O, fsync, atomic rename)
│   ├── storage/                # InternalKey, SkipList, MemTable, WAL, SSTable, BlockCache, VersionSet, Compaction
│   ├── protocol/               # Zero-allocation RESP2 streaming parser & serializer
│   ├── net/                    # Cross-platform Event Loop (epoll / WSAPoll), Connection state, Server
│   └── main.cpp                # CLI entry point cho server
├── tests/                      # Unit tests, Crash Injection tests, Concurrency stress tests
├── fuzz/                       # libFuzzer targets (resp_parser_fuzzer, sstable_decoder_fuzzer, wal_fuzzer)
├── benchmarks/                 # Google Benchmark (micro) + scripts chạy redis-benchmark (macro)
└── docs/
    ├── ARCHITECTURE.md
    ├── BENCHMARKS.md
    └── SECURITY_AND_RELIABILITY.md
```

---

## 3. Lộ trình Triển khai Chi tiết theo 6 Giai đoạn

### Giai đoạn 0: Nền móng Dự án, PAL và Binary Codec
*   **Mục tiêu:** Thiết lập quy trình build đa nền tảng sạch sẽ và lớp tiện ích cấp thấp an toàn bộ nhớ.
*   **Công việc cụ thể:**
    1.  Thiết lập `CMakeLists.txt`, `CMakePresets.json` và GitHub Actions CI chạy song song Ubuntu (GCC/Clang + ASan/UBSan) và Windows (MSVC).
    2.  Cài đặt `Status` (mã lỗi: `Ok`, `NotFound`, `Corruption`, `IOError`, `InvalidArgument`, `ResourceExhausted`) và `Result<T>`.
    3.  Cài đặt **Binary Codec** thao tác hoàn toàn qua `std::span<const std::byte>` và `std::span<std::byte>`: đọc/ghi `uint16_t`, `uint32_t`, `uint64_t` tường minh theo Little-Endian và Varint (không dùng `reinterpret_cast` lên struct).
    4.  Cài đặt **CRC32C** (Castagnoli polynomial `0x82F63B78`, dùng lookup table tính sẵn bằng `consteval` tại compile-time; có thể bổ sung hardware acceleration SSE4.2 ở giai đoạn tối ưu).
    5.  Cài đặt **Platform Abstraction Layer (PAL)** cho File I/O:
        *   `WritableFile`: `Append()`, `Flush()`, `Sync()` (`fdatasync`/`fsync` trên Linux; `FlushFileBuffers` trên Windows).
        *   `RandomAccessFile`: đọc an toàn đa luồng tại offset cố định (`pread` trên Linux; `ReadFile` với `OVERLAPPED` trên Windows).
        *   `AtomicRename()` và `SyncDirectory()` (đảm bảo metadata thư mục bền vững trên POSIX).
*   **Nghiệm thu:** Build pass trên Linux & Windows; unit test codec và CRC32C đối chiếu vector chuẩn vượt qua ASan/UBSan.

---

### Giai đoạn 1: In-Memory Engine (Arena Allocator & SkipList MemTable)
*   **Mục tiêu:** Làm chủ cấp phát bộ nhớ tùy chỉnh, alignment, object lifetime và cấu trúc dữ liệu ordered $O(\log N)$.
*   **Công việc cụ thể:**
    1.  **Arena Allocator:**
        *   Cấp phát theo block lớn (mặc định 4 KB - 64 KB), duy trì con trỏ `alloc_ptr_` và `alloc_bytes_remaining_`.
        *   Hỗ trợ `Allocate(size_t bytes)` và `AllocateAligned(size_t bytes, size_t alignment)` dùng toán tử bit đảm bảo đúng yêu cầu căn chỉnh (alignment) của CPU.
        *   Giải phóng toàn bộ vùng nhớ trong $O(1)$ theo số block khi MemTable bị hủy; không hỗ trợ `free` từng đối tượng lẻ.
    2.  **InternalKey Layout:**
        *   Cấu trúc: `[user_key bytes] + [8-byte trailer = (sequence_number << 8) | value_type]` (với `value_type`: `0 = Delete (Tombstone)`, `1 = Put`).
        *   Thứ tự sắp xếp (Comparator): `user_key` tăng dần theo thứ tự từ điển, nếu trùng `user_key` thì `sequence_number` **giảm dần**. Nguyên lý này giúp thao tác `Seek(user_key, snapshot_seq)` luôn chạm bản ghi mới nhất hợp lệ ở bước đầu tiên.
    3.  **SkipList:**
        *   Cài đặt SkipList tối đa 12 levels, cấp phát node trực tiếp từ `Arena` bằng placement `new` (chú ý lifetime và flexible/trailing array cho mảng con trỏ `next`).
        *   Hỗ trợ bộ lặp `Iterator` (`Seek`, `SeekToFirst`, `Next`, `Valid`, `Key`).
    4.  **MemTable:** Bọc `SkipList` + `Arena`, cung cấp `Add(seq, type, key, value)`, `Get(lookup_key)` và theo dõi `ApproximateMemoryUsage()`.
*   **Nghiệm thu:**
    *   Unit test kiểm tra ghi đè key, xóa bằng tombstone, đọc theo `sequence_number` cũ (MVCC cơ bản).
    *   Chạy Google Benchmark so sánh tốc độ chèn/đọc và mức tiêu thụ RAM của `Arena + SkipList` so với `std::map<std::string, std::string>`.

---

### Giai đoạn 2: Durability & Crash Recovery (Write-Ahead Log)
*   **Mục tiêu:** Đảm bảo không mất dữ liệu đã commit khi tiến trình bị kill đột ngột (`SIGKILL`) hoặc mất điện.
*   **Công việc cụ thể:**
    1.  **Định dạng bản ghi WAL (Framed Binary Format):**
        *   `[CRC32C: 4B][Length: 4B][Type: 1B][Payload: Length bytes]`
        *   `CRC32C` tính trên `[Length + Type + Payload]` để phát hiện mọi bit hỏng hoặc ghi dở dang (torn write).
    2.  **WAL Writer:**
        *   Hỗ trợ 2 chế độ cấu hình: `sync_every_write` (bền vững tuyệt đối, chậm hơn) và `group_commit / periodic_sync` (cân bằng throughput và độ bền).
    3.  **WAL Reader & Recovery Engine:**
        *   Đọc tuần tự từ đầu file khi khởi động DB để dựng lại `MemTable` và khôi phục `last_sequence_number`.
        *   Xử lý chặt 2 trường hợp lỗi:
            *   EOF dở dang ở bản ghi cuối cùng (torn write do mất điện giữa chừng) -> ghi log cảnh báo, cắt cụt phần rác (truncate) và khôi phục an toàn toàn bộ bản ghi hợp lệ trước đó.
            *   Checksum mismatch ở giữa file -> báo lỗi `Status::Corruption` (hoặc dừng recovery theo chính sách cấu hình, tuyệt đối không im lặng đọc dữ liệu hỏng).
*   **Nghiệm thu:**
    *   **Crash Injection Test:** Ghi 10.000 bản ghi vào WAL, tự động cắt cụt file ở nhiều vị trí ngẫu nhiên (giữa header, giữa payload, hỏng 1 bit CRC) rồi mở lại DB để xác minh tính nhất quán tuyệt đối.

---

### Giai đoạn 3: Persistent Storage (SSTable, Bloom Filter & LRU Block Cache)
*   **Mục tiêu:** Xây dựng định dạng lưu trữ chỉ đọc (immutable) tối ưu cho đĩa cứng, giảm tối đa Disk I/O khi đọc.
*   **Công việc cụ thể:**
    1.  **Cấu trúc file `.sst` (Sorted String Table):**
        ```text
        [Data Block 0][CRC32C: 4B]
        [Data Block 1][CRC32C: 4B]
        ...
        [Filter Block (Bloom Filter)][CRC32C: 4B]
        [Index Block (last_key -> BlockHandle{offset, size})][CRC32C: 4B]
        [Footer: 48 bytes cố định (filter_handle, index_handle, magic_number, footer_crc)]
        ```
    2.  **Data Block (kích thước đích ~4 KB):**
        *   Lưu các cặp `(InternalKey, Value)` đã sắp xếp kèm mảng offset ở cuối block (Restart Points) cho phép chạy **Binary Search** trực tiếp bên trong block trên RAM thay vì quét tuyến tính.
    3.  **Bloom Filter:**
        *   Cài đặt chuẩn sử dụng kỹ thuật Kirsch-Mitzenmacher (dùng 2 hàm hash độc lập để mô phỏng $k$ hàm hash, tỷ lệ false positive mục tiêu ~1%, tốn ~10 bits/key).
        *   Kiểm tra trên **user_key** (không kèm sequence trailer) để loại bỏ nhanh các SSTable không chứa key cần tìm mà không cần chạm vào Data Block trên đĩa.
    4.  **Sharded LRU Block Cache:**
        *   Cache các Data Block đã giải mã theo khóa `(file_number, block_offset)`.
        *   Chia thành 16 shard (dựa trên hash của key) với mutex riêng từng shard để giảm lock contention khi nhiều luồng đọc đồng thời.
    5.  **Two-Level Iterator:** Duyệt mượt toàn bộ key trên một SSTable (từ Index Block sang Data Block) phục vụ cho lệnh `SCAN` và quá trình Compaction.
*   **Nghiệm thu:**
    *   Kiểm chứng tỷ lệ False Positive thực tế của Bloom Filter trên 1 triệu key ngẫu nhiên.
    *   Đo tốc độ đọc điểm (`GET`) khi có/không có Bloom Filter và khi có/không có LRU Cache.
    *   Mọi phép đọc `offset + size` từ Index Block/Footer phải chống Integer Overflow và kiểm tra không vượt kích thước file.

---

### Giai đoạn 4: LSM-Tree Core, Compaction & Concurrency Control
*   **Mục tiêu:** Khép kín vòng đời dữ liệu từ RAM xuống đĩa đa tầng, xử lý đồng bộ đa luồng không xảy ra Data Race.
*   **Công việc cụ thể:**
    1.  **VersionSet & MANIFEST:**
        *   Lưu metadata của toàn bộ các file SSTable thuộc từng Level (`L0`, `L1`, ..., `Ln`) vào file `MANIFEST` dạng append-only.
        *   File `CURRENT` trỏ tới tên file `MANIFEST` đang hoạt động (cập nhật bằng cách ghi file tạm -> `fsync` -> `AtomicRename`).
    2.  **Background Flush (MemTable -> L0):**
        *   Khi `Active MemTable` vượt ngưỡng (ví dụ 16 MB hoặc 64 MB), chuyển nó thành `Immutable MemTable`, cấp phát `Active MemTable` mới cùng file WAL mới, và đánh thức background thread (`std::jthread` + `std::stop_token` + `std::condition_variable`).
        *   Ghi `Immutable MemTable` ra file L0 SSTable -> cập nhật `MANIFEST` -> xóa file WAL cũ.
    3.  **Leveled Compaction (L0 -> L1 -> ...):**
        *   L0 cho phép các SSTable có dải key chồng lấn (overlapping); từ L1 trở đi, các file trong cùng level có dải key hoàn toàn tách biệt và tăng dần.
        *   Khi số file L0 vượt ngưỡng (ví dụ 4 file) hoặc tổng dung lượng Level $i$ vượt ngưỡng ($10^i \times \text{base\_size}$), dùng **Merging Iterator** (Min-Heap $K$-way merge) gộp các SSTable liên quan:
            *   Giữ lại phiên bản mới nhất (hoặc mọi phiên bản mới hơn `oldest_active_snapshot_seq`).
            *   Dọn bỏ các Tombstone ở level cuối cùng (khi chắc chắn không có level sâu hơn chứa key cũ).
    4.  **Snapshot Isolation & Safe File Deletion:**
        *   Mỗi trạng thái `Version` được quản lý bằng `std::shared_ptr<const Version>` (bảo vệ trỏ hiện tại bằng mutex cực ngắn hoặc atomic).
        *   Luồng đọc giữ một bản sao `shared_ptr` của `Version` hiện tại (hoặc tạo `Snapshot` giữ `sequence_number`). File SSTable cũ chỉ bị xóa khỏi đĩa khi `Version` cũ hết tham chiếu (destructor chạy). Cơ chế này cho phép đọc không bị chặn bởi compaction và tuyệt đối không đọc phải file đã bị xóa.
    5.  **Write Stall / Backpressure:** Nếu tốc độ ghi quá nhanh khiến L0 tích tụ vượt ngưỡng cứng (ví dụ 12 file), tạm làm chậm hoặc chặn luồng ghi để background thread kịp xả tải, tránh tràn đĩa và tụt hiệu năng đọc.
*   **Nghiệm thu:**
    *   **Concurrency Stress Test dưới TSan:** 8 luồng ghi ngẫu nhiên + 8 luồng đọc/scan liên tục trong lúc Flush và Compaction chạy song song -> 0 data race, 0 deadlock, dữ liệu khớp 100% với một reference model đơn giản (`std::map`).
    *   **Kill Test trong lúc Compaction:** Đảm bảo không để lại file rác làm hỏng DB khi khởi động lại.

---

### Giai đoạn 5: Async Network Server & Giao thức Redis RESP2
*   **Mục tiêu:** Biến Storage Engine thành Network Database Server thực thụ, làm chủ non-blocking I/O và state-machine parsing.
*   **Công việc cụ thể:**
    1.  **Zero-Allocation RESP2 Streaming Parser:**
        *   Cài đặt dạng Finite State Machine (FSM) vận hành trên buffer nhận của từng kết nối (`std::span<const char>`).
        *   Xử lý chính xác 2 tình huống mạng thực tế:
            *   **Partial Read:** Một lệnh bị tách qua nhiều gói TCP.
            *   **Pipelining:** Nhiều lệnh nằm dính liền nhau trong cùng một lần `recv()`.
        *   Hỗ trợ tối thiểu các kiểu RESP2: Array (`*`), Bulk String (`$`), Simple String (`+`), Error (`-`), Integer (`:`).
    2.  **Cross-Platform Non-Blocking Reactor:**
        *   Tách lớp `EventLoop` mỏng: dùng **`epoll`** (Edge-Triggered hoặc Level-Triggered) trên Linux và **`WSAPoll`** trên Windows (đều theo mô hình readiness-based để dùng chung toàn bộ logic Connection State Machine phía trên).
        *   *Ghi chú đánh đổi (ghi vào `ARCHITECTURE.md`):* Giải thích rõ sự khác biệt giữa readiness-based (`epoll`/`WSAPoll`) và completion-based (`io_uring`/IOCP) — lý do chọn `epoll`/`WSAPoll` để tối ưu tính di động giữa Linux/Windows mà không cần abstraction nặng.
        *   Mỗi kết nối có `read_buffer` và `write_buffer` riêng; tách luồng I/O và Worker Pool (hoặc giao việc cho Storage Engine) để thao tác Disk I/O không làm treo Event Loop.
    3.  **Tập lệnh Redis hỗ trợ (MVP chuẩn thực tế):**
        *   Bắt buộc: `PING`, `SET key val [EX seconds]`, `GET key`, `DEL key [key ...]`, `MGET key [key ...]`, `EXISTS key`, `TTL key`, `SCAN cursor [MATCH prefix*] [COUNT n]`, `INFO`, `SHUTDOWN`.
        *   **Cơ chế TTL/EXPIRE:** Lưu thêm `expire_at_ms` trong payload/metadata; xử lý lazy expiration khi đọc (`GET`) và dọn dẹp triệt để trong quá trình Compaction.
    4.  **Graceful Shutdown:** Bắt tín hiệu `SIGINT`/`SIGTERM`, ngừng nhận kết nối mới, chờ hoàn tất lệnh đang chạy, flush WAL, dừng background threads sạch sẽ rồi mới thoát.
*   **Nghiệm thu:**
    *   Kết nối trực tiếp bằng `redis-cli` và một script Python dùng `redis-py` chạy toàn bộ bộ lệnh trên.
    *   Chạy được `redis-benchmark -t set,get -n 100000 -c 50 -P 16` không lỗi, không leak socket/RAM.

---

### Giai đoạn 6: Gia cố Bảo mật, Fuzzing, Profiling & Đóng gói Phỏng vấn
*   **Mục tiêu:** Đưa dự án từ mức "chạy được" lên mức "kỹ sư Systems thực thụ" với bằng chứng kiểm thử và đo đạc rõ ràng.
*   **Công việc cụ thể:**
    1.  **Phòng thủ Bề mặt Tấn công (Security Hardening):**
        *   **RESP OOM DoS Prevention:** Áp giới hạn cứng `max_bulk_string_bytes` (ví dụ 16 MB), `max_array_elements` (ví dụ 1024), `max_read_buffer_bytes`. Tuyệt đối không `reserve()` bộ nhớ theo giá trị độ dài client khai báo trước khi kiểm tra ngưỡng.
        *   **Connection & Slowloris Defense:** Áp `max_connections` và `idle_timeout_sec` đóng các kết nối mở nhưng không gửi hoàn chỉnh lệnh.
        *   **Corrupted Disk Resilience:** Kiểm tra mọi độ dài/offset khi mở SSTable và WAL, chống đọc vượt biên khi file bị sửa đổi trái phép.
    2.  **Fuzz Testing (Clang `libFuzzer`):**
        *   Target 1 (`resp_parser_fuzzer`): Bắn byte ngẫu nhiên (bao gồm các độ dài âm, cực lớn, thiếu `\r\n`) vào RESP2 parser.
        *   Target 2 (`sstable_decoder_fuzzer`): Bắn file nhị phân biến dạng vào SSTable Reader & Iterator.
        *   Target 3 (`wal_recovery_fuzzer`): Bắn file WAL bị cắt/nhiễu vào WAL Reader.
        *   Chạy mỗi target tối thiểu 10 triệu iterations dưới ASan + UBSan và lưu corpus các case khó.
    3.  **Profiling & Tối ưu dựa trên dữ liệu (Linux `perf`):**
        *   Dùng `perf record -g` + Flamegraph khi chạy `redis-benchmark` để tìm 2-3 bottleneck thực sự (ví dụ: copy string thừa khi serialize, lock contention trên MemTable/BlockCache, syscall quá nhiều).
        *   Tối ưu từng điểm và ghi lại bảng **Trước / Sau** (throughput ops/sec, P50/P99 latency, CPU usage).
    4.  **Đóng gói Portfolio cho Phỏng vấn:**
        *   `ARCHITECTURE.md`: Sơ đồ kiến trúc, format file nhị phân, và bảng phân tích Trade-offs (SkipList vs RB-Tree, LSM vs B-Tree, Leveled vs Size-Tiered Compaction, Arena vs `malloc`, `epoll`/`WSAPoll` vs `io_uring`/IOCP).
        *   `BENCHMARKS.md`: Cấu hình phần cứng, compiler flags, lệnh tái lập 1 dòng, kết quả `redis-benchmark` (so sánh trực tiếp với SQLite và Redis ở cùng workload ghi/đọc trên tập dữ liệu lớn).
        *   `SECURITY_AND_RELIABILITY.md`: Tóm tắt kết quả Fuzzing, Crash Injection test và các cơ chế chống DoS.
        *   Kịch bản Demo 3 phút: Bật server -> chạy `redis-benchmark` -> mở `redis-cli` truy vấn -> chạy `kill -9` -> khởi động lại chứng minh khôi phục 100% dữ liệu từ WAL & SSTable.

---
---

# PHẦN 2: HANDOFF SPECIFICATION — PHƯƠNG ÁN A
## Edge-to-Core Time-Series Telemetry Engine (TSDB Server + ESP32 Firmware)

> **Hướng dẫn sử dụng:** Khi đã hoàn thành Phương án B ở Phần 1, sao chép toàn bộ nội dung từ mục `### 1. Bối cảnh` đến hết Phần 2 và gửi cho bất kỳ AI nào để tạo kế hoạch triển khai chi tiết cho Phương án A.

### 1. Bối cảnh và Nền tảng Người dùng (Context)
*   **Trình độ hiện tại (sau khi xong Phương án B):** Đã tự xây dựng thành công một LSM-Tree KV Store bằng C++20 trên Linux & Windows. Đã nắm vững: CMake Presets, `Result<T>` (no-exception hot path), explicit Endianness Binary Codec (`std::span`), CRC32C, Arena Allocator, WAL & Crash Recovery, Immutable Disk Files, `std::jthread`/concurrency, ASan/UBSan/TSan, `libFuzzer`, `perf` Flamegraph.
*   **Hệ quả cho kế hoạch:** Không cần giảng lại các khái niệm C++ cơ bản hay cách thiết lập WAL/Arena cơ bản. Kế hoạch mới cần tập trung vào **các kỹ thuật đặc thù mới** của Time-Series Engine và Hệ thống Nhúng (Embedded) trên phần cứng thật.
*   **Môi trường phần cứng/phần mềm:** Linux, Windows và vi điều khiển **ESP32** (dùng **ESP-IDF v5.x**, không dùng Arduino framework).

### 2. Mục tiêu Sản phẩm và Giá trị Thực tế
Xây dựng một hệ thống thu thập, nén và truy vấn dữ liệu chuỗi thời gian (**Time-Series Telemetry Engine**) gồm 2 thành phần dùng chung một thư viện lõi C++20 (`shared-core`):
1.  **Edge Firmware (ESP32):** Đọc dữ liệu cảm biến thực (BME280/MPU6050 qua I2C/SPI hoặc chỉ số nội bộ của ESP32 như nhiệt độ chip/ADC/free heap), nén dữ liệu tại biên mà không cấp phát heap động, lưu đệm xuống Flash khi mất Wi-Fi và tự đồng bộ bù (backfill) khi có mạng.
2.  **Core TSDB Server (Linux/Windows):** Tiếp nhận luồng dữ liệu đồng thời từ nhiều thiết bị (ESP32 thật + công cụ replay giả lập hàng trăm thiết bị từ dữ liệu thực), nén sâu theo cột thời gian (Delta-of-Delta + Gorilla XOR), lưu thành các Immutable Time Segments, và cung cấp Query CLI tính toán thống kê theo cửa sổ thời gian (`min`, `max`, `avg`, `P99`).

### 3. Ràng buộc Kỹ thuật Cứng (Non-Negotiable Constraints)
*   **Thư viện lõi dùng chung (`shared-core`):**
    *   Biên dịch bằng **C++20** với cờ bắt buộc `-fno-exceptions -fno-rtti` để chạy đồng nhất trên cả Xtensa/RISC-V 32-bit (ESP32) và x86_64/ARM64 64-bit (Linux/Windows).
    *   **Zero-Heap trên Hot Path:** Cấm cấp phát động (`new`/`malloc`/`std::vector` resize động) trong vòng lặp đọc cảm biến, nén frame và giải mã giao thức.
    *   Dùng chung duy nhất 1 codebase cho Protocol Framing, CRC32C, BitWriter/BitReader và Compression Codec (tránh lệch giao thức giữa firmware và server).
*   **Kỹ thuật C++ & Systems trọng tâm mới cần học sâu:**
    *   **Bit-Level Time-Series Compression:** Tự cài đặt `BitWriter`/`BitReader`, nén timestamp bằng **Delta-of-Delta Encoding** và nén giá trị `float`/`double` bằng **Facebook Gorilla XOR Encoding** (mục tiêu đạt ~1.5 - 3 bytes/điểm dữ liệu).
    *   **Lock-Free Concurrency (C++ Memory Model):** Tự viết **Lock-Free SPSC Ring Buffer** (dùng `std::atomic` với `memory_order_acquire`/`release`, chống False Sharing bằng `alignas(64)`) để tách biệt task/ISR thu thập dữ liệu với task mạng trên ESP32; và **Bounded MPSC Queue** trên Server.
    *   **Memory-Mapped Storage (PAL mở rộng):** Bổ sung `mmap` (Linux) / `MapViewOfFile` (Windows) vào lớp PAL để đọc các Immutable Time Segments và Sparse Time Index theo kiểu Zero-Copy.
    *   **Embedded Real-World Constraints:** Quản lý FreeRTOS tasks, stack high-water mark, phân vùng raw Flash Ring Buffer (chịu mất điện đột ngột, cân bằng hao mòn cơ bản - wear leveling), kiểm soát chặt RAM/Flash footprint.

### 4. Yêu cầu Bảo mật và Độ tin cậy (Security & Reliability)
*   **Chống lỗi bộ nhớ & cross-platform UB:** Toàn bộ Binary Wire Protocol phải định nghĩa kích thước cố định, thứ tự byte tường minh (Big-Endian), kiểm tra chống **32-bit Integer Overflow** (đặc biệt quan trọng trên ESP32 32-bit `size_t`).
*   **Xác thực và Chống giả mạo Telemetry:** Tích hợp mã xác thực bản tin (**HMAC-SHA256** bằng mbedTLS sẵn có trên ESP-IDF / OpenSSL hoặc cài đặt gọn) kèm `device_id` và `monotonic_sequence_number` để chống Spoofing và Replay Attack trong mạng nội bộ.
*   **Chống OOM DoS & Quá tải:** Server áp dụng giới hạn `max_frame_size`, `max_connections` và cơ chế backpressure rõ ràng; ESP32 áp dụng chính sách overwrite cũ nhất hoặc drop có kiểm soát khi Flash Ring Buffer đầy.
*   **Kiểm chứng bắt buộc:**
    *   Host (`shared-core` + Server): ASan, UBSan, TSan, `libFuzzer` cho binary frame decoder và Gorilla bit-stream decoder, Crash Injection test cho WAL & Flash Ring Buffer.
    *   ESP32: Soak test chạy liên tục 24 giờ chứng minh **zero heap fragmentation** (free heap không giảm theo thời gian) và kiểm thử thực tế kịch bản rút Wi-Fi -> ghi Flash -> cắm lại Wi-Fi -> server nhận đủ dữ liệu không trùng lặp (idempotent ingestion).

### 5. Yêu cầu dành cho AI tiếp theo khi lập kế hoạch
Khi nhận bản đặc tả này, hãy lập kế hoạch triển khai chi tiết theo từng giai đoạn (Core-First: hoàn thiện toàn bộ `shared-core` + TSDB Server chạy được với dữ liệu thật trên Linux/Windows trước, sau đó mới tích hợp ESP32), bao gồm:
1.  Cấu trúc repository kết hợp **CMake (Host)** và **ESP-IDF Component (`shared-core`)** mà không trùng lặp mã nguồn.
2.  Đặc tả chi tiết từng byte cho **Binary Wire Protocol** (header, payload, HMAC tag, CRC32C) và định dạng file **Time Segment + Sparse Index** trên đĩa.
3.  Thiết kế chi tiết cấu trúc dữ liệu của **Lock-Free SPSC Ring Buffer** và **Gorilla Bit-Stream Encoder/Decoder**.
4.  Lộ trình các mốc nghiệm thu (Definition of Done), bộ dữ liệu thực để benchmark (tỷ lệ nén, throughput, query latency so với SQLite/TimescaleDB cơ bản), và kịch bản demo phỏng vấn (chạy được cả khi chỉ có laptop lẫn khi cắm phần cứng ESP32 thật).