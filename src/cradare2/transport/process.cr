require "./transport"
require "../util/locator"
require "../error"

module Cradare2
  module Transport
    {% if flag?(:win32) %}
      lib LibWin32PipeTransport
        HANDLE_FLAG_INHERIT  = 0x00000001_u32
        STARTF_USESTDHANDLES = 0x00000100_u32
        CREATE_NO_WINDOW     = 0x08000000_u32

        fun CreatePipe(
          hReadPipe : LibC::HANDLE*,
          hWritePipe : LibC::HANDLE*,
          lpPipeAttributes : LibC::SECURITY_ATTRIBUTES*,
          nSize : UInt32,
        ) : Int32

        fun SetHandleInformation(
          hObject : LibC::HANDLE,
          dwMask : UInt32,
          dwFlags : UInt32,
        ) : Int32

        fun PeekNamedPipe(
          hNamedPipe : LibC::HANDLE,
          lpBuffer : Void*,
          nBufferSize : UInt32,
          lpBytesRead : UInt32*,
          lpTotalBytesAvail : UInt32*,
          lpBytesLeftThisMessage : UInt32*,
        ) : Int32

        fun WaitForSingleObject(
          hHandle : LibC::HANDLE,
          dwMilliseconds : UInt32,
        ) : UInt32
      end
    {% elsif flag?(:unix) && !flag?(:wasm) %}
      lib LibUnixPipeTransport
        struct PollFd
          fd : Int32
          events : Int16
          revents : Int16
        end

        POLLIN = 0x0001_i16

        fun r2_pipe_poll = poll(fds : Void*, nfds : UInt64, timeout : Int32) : Int32
      end
    {% end %}

    # Spawns a local radare2 child process using `-q0` null-byte delimited pipe mode.
    # Uses raw OS synchronous pipes and `::Thread::Mutex` so blocking commands like `dc`
    # execute safely from both regular Crystal fibers and raw OS worker threads (`::Thread.new`)
    # without touching `Fiber#execution_context` or IOCP event loops.
    class ProcessTransport < Base
      getter target : String
      getter pid : Int64 = 0_i64
      getter? closed : Bool = false

      @mutex : ::Thread::Mutex = ::Thread::Mutex.new
      @read_buf : Bytes = Bytes.new(4096)
      @buf_pos : Int32 = 0
      @buf_len : Int32 = 0

      {% if flag?(:win32) %}
        @h_stdin_write : LibC::HANDLE = LibC::INVALID_HANDLE_VALUE
        @h_stdout_read : LibC::HANDLE = LibC::INVALID_HANDLE_VALUE
        @h_stderr_read : LibC::HANDLE = LibC::INVALID_HANDLE_VALUE
        @h_process : LibC::HANDLE = LibC::INVALID_HANDLE_VALUE
      {% else %}
        @process : Process? = nil
        @in_fd : Int32 = -1
        @out_fd : Int32 = -1
        @err_fd : Int32 = -1
      {% end %}

      def initialize(
        @target : String,
        flags : Array(String) = [] of String,
        debug : Bool = false,
        write : Bool = false,
        r2_path : String? = nil,
        @timeout : Time::Span? = nil,
        load_rc : Bool = false,
      )
        bin = Util::Locator.find_r2(r2_path)

        args = [] of String
        args << "-N" unless load_rc || flags.includes?("-N")
        args.concat(flags)
        args << "-d" if debug
        args << "-w" if write
        args << "-q0"
        args << @target

        spawn_raw_process(bin, args)

        # Initial handshake: r2 -q0 outputs an initial null-byte delimiter upon startup
        read_handshake
      end

      # Executes an r2 command string and returns its output up to the null byte terminator.
      def cmd(command : String) : String
        raise SessionClosedError.new("Cannot execute command on a closed radare2 session") if @closed

        @mutex.synchronize do
          raise SessionClosedError.new("Cannot execute command on a closed radare2 session") if @closed
          write_command(command)
          read_until_nul(@timeout)
        end
      end

      # Closes the r2 session by sending "q!" and terminating the child process.
      def close : Nil
        return if @closed
        @closed = true

        {% if flag?(:win32) %}
          if @h_stdin_write != LibC::INVALID_HANDLE_VALUE
            quit_cmd = "q!\n"
            written = 0_u32
            LibC.WriteFile(@h_stdin_write, quit_cmd.to_unsafe, quit_cmd.bytesize.to_u32, pointerof(written), Pointer(LibC::OVERLAPPED).null)
          end
          cleanup_handles_win32
        {% else %}
          if @in_fd >= 0
            quit_cmd = "q!\n"
            LibC.write(@in_fd, quit_cmd.to_unsafe.as(Void*), quit_cmd.bytesize)
          end
          cleanup_process_unix
        {% end %}
      end

      private def read_handshake : Nil
        read_until_nul(@timeout)
      rescue ex : TimeoutError
        close
        raise TimeoutError.new("Startup handshake timed out: #{ex.message}")
      rescue ex : ProcessTerminatedError
        err_diag = ex.message || ""
        close
        if err_diag.includes?("Radare2 stderr:")
          raise ProcessTerminatedError.new("Failed to receive initial startup handshake from radare2 process#{err_diag.sub(/^[^\n]*/, "")}")
        else
          raise ProcessTerminatedError.new("Failed to receive initial startup handshake from radare2 process#{read_stderr_diagnostic}")
        end
      end

      private def write_command(command : String) : Nil
        payload = "#{command}\n"
        {% if flag?(:win32) %}
          total = payload.bytesize.to_u32
          offset = 0_u32
          while offset < total
            written = 0_u32
            ok = LibC.WriteFile(
              @h_stdin_write,
              payload.to_unsafe + offset,
              total - offset,
              pointerof(written),
              Pointer(LibC::OVERLAPPED).null
            )
            if ok == 0
              raise TransportError.new("Failed to send command to radare2 (Win32 WriteFile failed)")
            end
            offset += written
          end
        {% else %}
          total = payload.bytesize
          offset = 0
          while offset < total
            n = LibC.write(@in_fd, (payload.to_unsafe + offset).as(Void*), total - offset)
            if n < 0
              next if Errno.value == Errno::EINTR
              raise TransportError.new("Failed to send command to radare2 (errno=#{Errno.value})")
            end
            offset += n.to_i32
          end
        {% end %}
      rescue ex : TransportError
        raise ex
      rescue ex
        raise TransportError.new("Failed to send command to radare2: #{ex.message}", cause: ex)
      end

      private def read_until_nul(span : Time::Span?) : String
        io = IO::Memory.new
        deadline = span ? (Time.instant + span) : nil

        loop do
          if @buf_pos < @buf_len
            rel = find_nul_in_buffer
            if rel >= 0
              io.write(@read_buf[@buf_pos, rel]) if rel > 0
              @buf_pos += rel + 1
              return io.to_s
            else
              rem = @buf_len - @buf_pos
              io.write(@read_buf[@buf_pos, rem]) if rem > 0
              @buf_pos = 0
              @buf_len = 0
            end
          end

          wait_for_readable!(deadline, span)
          bytes_read = raw_read_into_buffer
          if bytes_read <= 0
            err_diag = read_stderr_diagnostic
            raise ProcessTerminatedError.new("Unexpected EOF while reading radare2 response (process may have crashed or exited)#{err_diag}")
          end
          @buf_pos = 0
          @buf_len = bytes_read
        end
      end

      private def find_nul_in_buffer : Int32
        idx = @buf_pos
        while idx < @buf_len
          return idx - @buf_pos if @read_buf[idx] == 0_u8
          idx += 1
        end
        -1
      end

      private def wait_for_readable!(deadline : Time::Instant?, span : Time::Span?) : Nil
        return unless dl = deadline
        {% if flag?(:win32) %}
          loop do
            avail = 0_u32
            ok = LibWin32PipeTransport.PeekNamedPipe(
              @h_stdout_read,
              Pointer(Void).null,
              0_u32,
              Pointer(UInt32).null,
              pointerof(avail),
              Pointer(UInt32).null
            )
            # If pipe broke (ok == 0) or bytes are waiting (avail > 0), proceed to ReadFile
            return if ok == 0 || avail > 0_u32
            if Time.instant >= dl
              secs = span ? span.total_seconds : 0.0
              raise TimeoutError.new("Radare2 command timed out after #{secs} seconds")
            end
            Crystal::System::Thread.sleep(2.milliseconds)
          end
        {% elsif flag?(:unix) && !flag?(:wasm) %}
          loop do
            rem_ms = ((dl - Time.instant).total_milliseconds).to_i32
            if rem_ms <= 0
              secs = span ? span.total_seconds : 0.0
              raise TimeoutError.new("Radare2 command timed out after #{secs} seconds")
            end
            pfd = LibUnixPipeTransport::PollFd.new
            pfd.fd = @out_fd
            pfd.events = LibUnixPipeTransport::POLLIN
            pfd.revents = 0_i16
            rc = LibUnixPipeTransport.r2_pipe_poll(pointerof(pfd).as(Void*), 1_u64, rem_ms)
            if rc > 0
              return
            elsif rc == 0
              secs = span ? span.total_seconds : 0.0
              raise TimeoutError.new("Radare2 command timed out after #{secs} seconds")
            else
              next if Errno.value == Errno::EINTR
              return
            end
          end
        {% end %}
      end

      private def raw_read_into_buffer : Int32
        {% if flag?(:win32) %}
          read_n = 0_u32
          ok = LibC.ReadFile(
            @h_stdout_read,
            @read_buf.to_unsafe,
            @read_buf.size.to_u32,
            pointerof(read_n),
            Pointer(LibC::OVERLAPPED).null
          )
          return 0 if ok == 0 || read_n == 0_u32
          read_n.to_i32
        {% else %}
          loop do
            n = LibC.read(@out_fd, @read_buf.to_unsafe.as(Void*), @read_buf.size)
            if n < 0
              next if Errno.value == Errno::EINTR
              return 0
            end
            return n.to_i32
          end
        {% end %}
      end

      private def read_stderr_diagnostic : String
        {% if flag?(:win32) %}
          return "" if @h_stderr_read == LibC::INVALID_HANDLE_VALUE
          io = IO::Memory.new
          tmp = Bytes.new(1024)
          # Wait briefly (up to 30ms) in case child just flushed stderr on exit
          3.times do
            avail = 0_u32
            ok = LibWin32PipeTransport.PeekNamedPipe(@h_stderr_read, Pointer(Void).null, 0_u32, Pointer(UInt32).null, pointerof(avail), Pointer(UInt32).null)
            if ok != 0 && avail > 0_u32
              while avail > 0_u32
                to_read = avail < tmp.size.to_u32 ? avail : tmp.size.to_u32
                got = 0_u32
                rok = LibC.ReadFile(@h_stderr_read, tmp.to_unsafe, to_read, pointerof(got), Pointer(LibC::OVERLAPPED).null)
                break if rok == 0 || got == 0_u32
                io.write(tmp[0, got.to_i32])
                ok2 = LibWin32PipeTransport.PeekNamedPipe(@h_stderr_read, Pointer(Void).null, 0_u32, Pointer(UInt32).null, pointerof(avail), Pointer(UInt32).null)
                break if ok2 == 0
              end
              break
            end
            Crystal::System::Thread.sleep(10.milliseconds)
          end
          err_text = io.to_s.strip
          err_text.empty? ? "" : "\nRadare2 stderr:\n#{err_text}"
        {% elsif flag?(:unix) && !flag?(:wasm) %}
          return "" if @err_fd < 0
          io = IO::Memory.new
          tmp = Bytes.new(1024)
          pfd = LibUnixPipeTransport::PollFd.new
          pfd.fd = @err_fd
          pfd.events = LibUnixPipeTransport::POLLIN
          pfd.revents = 0_i16
          if LibUnixPipeTransport.r2_pipe_poll(pointerof(pfd).as(Void*), 1_u64, 30) > 0
            loop do
              n = LibC.read(@err_fd, tmp.to_unsafe.as(Void*), tmp.size)
              break if n <= 0
              io.write(tmp[0, n.to_i32])
              pfd.revents = 0_i16
              break if LibUnixPipeTransport.r2_pipe_poll(pointerof(pfd).as(Void*), 1_u64, 0) <= 0
            end
          end
          err_text = io.to_s.strip
          err_text.empty? ? "" : "\nRadare2 stderr:\n#{err_text}"
        {% else %}
          ""
        {% end %}
      rescue
        ""
      end

      private def spawn_raw_process(bin : String, args : Array(String)) : Nil
        {% if flag?(:win32) %}
          sa = LibC::SECURITY_ATTRIBUTES.new
          sa.nLength = sizeof(LibC::SECURITY_ATTRIBUTES).to_u32
          sa.bInheritHandle = 1

          in_r = LibC::INVALID_HANDLE_VALUE
          in_w = LibC::INVALID_HANDLE_VALUE
          out_r = LibC::INVALID_HANDLE_VALUE
          out_w = LibC::INVALID_HANDLE_VALUE
          err_r = LibC::INVALID_HANDLE_VALUE
          err_w = LibC::INVALID_HANDLE_VALUE

          if LibWin32PipeTransport.CreatePipe(pointerof(in_r), pointerof(in_w), pointerof(sa), 0_u32) == 0
            raise TransportError.new("Failed to create stdin pipe for radare2")
          end
          LibWin32PipeTransport.SetHandleInformation(in_w, LibWin32PipeTransport::HANDLE_FLAG_INHERIT, 0_u32)

          if LibWin32PipeTransport.CreatePipe(pointerof(out_r), pointerof(out_w), pointerof(sa), 0_u32) == 0
            LibC.CloseHandle(in_r)
            LibC.CloseHandle(in_w)
            raise TransportError.new("Failed to create stdout pipe for radare2")
          end
          LibWin32PipeTransport.SetHandleInformation(out_r, LibWin32PipeTransport::HANDLE_FLAG_INHERIT, 0_u32)

          if LibWin32PipeTransport.CreatePipe(pointerof(err_r), pointerof(err_w), pointerof(sa), 0_u32) == 0
            LibC.CloseHandle(in_r)
            LibC.CloseHandle(in_w)
            LibC.CloseHandle(out_r)
            LibC.CloseHandle(out_w)
            raise TransportError.new("Failed to create stderr pipe for radare2")
          end
          LibWin32PipeTransport.SetHandleInformation(err_r, LibWin32PipeTransport::HANDLE_FLAG_INHERIT, 0_u32)

          si = LibC::STARTUPINFOW.new
          si.cb = sizeof(LibC::STARTUPINFOW).to_u32
          si.dwFlags = LibWin32PipeTransport::STARTF_USESTDHANDLES
          si.hStdInput = in_r
          si.hStdOutput = out_w
          si.hStdError = err_w

          pi = LibC::PROCESS_INFORMATION.new
          cmd_str = ([Process.quote_windows(bin)] + args.map { |arg| Process.quote_windows(arg) }).join(" ")
          wcmd = cmd_str.to_utf16
          wcmd_buf = Slice(UInt16).new(wcmd.size + 1, 0_u16)
          wcmd.copy_to(wcmd_buf)

          ok = LibC.CreateProcessW(
            Pointer(UInt16).null,
            wcmd_buf.to_unsafe,
            Pointer(LibC::SECURITY_ATTRIBUTES).null,
            Pointer(LibC::SECURITY_ATTRIBUTES).null,
            1,
            LibWin32PipeTransport::CREATE_NO_WINDOW,
            Pointer(Void).null,
            Pointer(UInt16).null,
            pointerof(si),
            pointerof(pi)
          )

          LibC.CloseHandle(in_r)
          LibC.CloseHandle(out_w)
          LibC.CloseHandle(err_w)

          if ok == 0
            LibC.CloseHandle(in_w)
            LibC.CloseHandle(out_r)
            LibC.CloseHandle(err_r)
            raise TransportError.new("Failed to spawn radare2 process (#{bin})")
          end

          LibC.CloseHandle(pi.hThread)
          @h_stdin_write = in_w
          @h_stdout_read = out_r
          @h_stderr_read = err_r
          @h_process = pi.hProcess
          @pid = pi.dwProcessId.to_i64
        {% else %}
          proc = Process.new(
            command: bin,
            args: args,
            input: Process::Redirect::Pipe,
            output: Process::Redirect::Pipe,
            error: Process::Redirect::Pipe
          )
          @process = proc
          @pid = proc.pid.to_i64
          in_io = proc.input.as(IO::FileDescriptor)
          out_io = proc.output.as(IO::FileDescriptor)
          err_io = proc.error.as(IO::FileDescriptor)
          @in_fd = in_io.fd
          @out_fd = out_io.fd
          @err_fd = err_io.fd

          # Ensure OS descriptors are in synchronous blocking mode for raw LibC.read/write
          [@in_fd, @out_fd, @err_fd].each do |fd|
            {% if flag?(:unix) && !flag?(:wasm) %}
              fl = LibC.fcntl(fd, LibC::F_GETFL)
              if fl >= 0 && (fl & LibC::O_NONBLOCK) != 0
                LibC.fcntl(fd, LibC::F_SETFL, fl & ~LibC::O_NONBLOCK)
              end
            {% end %}
          end
        {% end %}
      rescue ex : TransportError
        raise ex
      rescue ex
        raise TransportError.new("Failed to spawn radare2 process (#{bin}): #{ex.message}", cause: ex)
      end

      {% if flag?(:win32) %}
        private def cleanup_handles_win32 : Nil
          if @h_stdin_write != LibC::INVALID_HANDLE_VALUE
            LibC.CloseHandle(@h_stdin_write)
            @h_stdin_write = LibC::INVALID_HANDLE_VALUE
          end
          if @h_stdout_read != LibC::INVALID_HANDLE_VALUE
            LibC.CloseHandle(@h_stdout_read)
            @h_stdout_read = LibC::INVALID_HANDLE_VALUE
          end
          if @h_stderr_read != LibC::INVALID_HANDLE_VALUE
            LibC.CloseHandle(@h_stderr_read)
            @h_stderr_read = LibC::INVALID_HANDLE_VALUE
          end
          if @h_process != LibC::INVALID_HANDLE_VALUE
            # Give r2 up to 150ms to exit cleanly after "q!", then terminate if needed
            wait_rc = LibWin32PipeTransport.WaitForSingleObject(@h_process, 150_u32)
            if wait_rc != 0_u32
              LibC.TerminateProcess(@h_process, 0_u32)
            end
            LibC.CloseHandle(@h_process)
            @h_process = LibC::INVALID_HANDLE_VALUE
          end
        end
      {% else %}
        private def cleanup_process_unix : Nil
          if proc = @process
            begin
              proc.input?.try(&.close) rescue nil
              proc.output?.try(&.close) rescue nil
              proc.error?.try(&.close) rescue nil
            rescue
            end
            begin
              if proc.exists?
                proc.terminate(graceful: false) rescue nil
                proc.wait rescue nil
              end
            rescue
            end
          end
          @in_fd = -1
          @out_fd = -1
          @err_fd = -1
          @process = nil
        end
      {% end %}
    end
  end
end
