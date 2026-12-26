// A small WASI preview1 shim so the scaupdb module can start in the page.
// File calls fail: this shell keeps tables in memory.

const SUCCESS = 0;
const BADF = 8;
const NOSYS = 52;

export function wasiImports(getMemory) {
  const view = () => new DataView(getMemory().buffer);
  const bytes = () => new Uint8Array(getMemory().buffer);

  function writeU32(ptr, value) {
    view().setUint32(ptr, value, true);
  }

  function writeU64(ptr, value) {
    view().setBigUint64(ptr, BigInt(value), true);
  }

  return {
    random_get(ptr, len) {
      crypto.getRandomValues(bytes().subarray(ptr, ptr + len));
      return SUCCESS;
    },
    clock_time_get(_id, _precision, out) {
      writeU64(out, BigInt(Math.round(performance.now() * 1e6)));
      return SUCCESS;
    },
    clock_res_get(_id, out) {
      writeU64(out, 1000n);
      return SUCCESS;
    },
    poll_oneoff(_in, _out, _count, nevents) {
      writeU32(nevents, 0);
      return SUCCESS;
    },
    environ_sizes_get(count, size) {
      writeU32(count, 0);
      writeU32(size, 0);
      return SUCCESS;
    },
    environ_get() {
      return SUCCESS;
    },
    fd_write(fd, iovs, iovsLen, nwritten) {
      if (fd !== 1 && fd !== 2) return BADF;
      let written = 0;
      const mem = view();
      for (let i = 0; i < iovsLen; i++) {
        const ptr = mem.getUint32(iovs + i * 8, true);
        const len = mem.getUint32(iovs + i * 8 + 4, true);
        written += len;
        void ptr;
      }
      writeU32(nwritten, written);
      return SUCCESS;
    },
    fd_read(_fd, _iovs, _iovsLen, nread) {
      writeU32(nread, 0);
      return SUCCESS;
    },
    fd_close() {
      return SUCCESS;
    },
    fd_seek(_fd, _offset, _whence, out) {
      writeU64(out, 0n);
      return SUCCESS;
    },
    fd_fdstat_get(_fd, stat) {
      bytes().fill(0, stat, stat + 24);
      return SUCCESS;
    },
    fd_filestat_get(_fd, stat) {
      bytes().fill(0, stat, stat + 64);
      return SUCCESS;
    },
    fd_filestat_set_size() {
      return NOSYS;
    },
    fd_filestat_set_times() {
      return NOSYS;
    },
    fd_sync() {
      return SUCCESS;
    },
    fd_pread() {
      return NOSYS;
    },
    fd_pwrite() {
      return NOSYS;
    },
    fd_readdir() {
      return NOSYS;
    },
    path_open() {
      return NOSYS;
    },
    path_filestat_get() {
      return NOSYS;
    },
    path_create_directory() {
      return NOSYS;
    },
    path_unlink_file() {
      return NOSYS;
    },
    path_remove_directory() {
      return NOSYS;
    },
    path_rename() {
      return NOSYS;
    },
    path_symlink() {
      return NOSYS;
    },
    path_readlink() {
      return NOSYS;
    },
    path_link() {
      return NOSYS;
    },
  };
}
