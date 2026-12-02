module Cradare2
  module Util
    # Demangler for Crystal, C++, and Rust symbol names, with full support for
    # LLVM/MSVC PDB hex-escaped symbols, operator overloads, and generic types.
    module Demangler
      MAX_CACHE_ENTRIES = 50_000
      @@cache = Hash(String, String).new
      @@mutex = Mutex.new

      # Demangles a symbol name. If an optional radare2 command runner is given,
      # it can query radare2's built-in demangler (`?m`) for C++/Rust/MSVC symbols.
      def self.demangle(symbol : String, client : Transport::Base? = nil) : String
        return symbol if symbol.empty?

        @@mutex.synchronize do
          if cached = @@cache[symbol]?
            return cached
          end
        end

        demangled = demangle_internal(symbol, client)

        @@mutex.synchronize do
          if @@cache.size >= MAX_CACHE_ENTRIES
            @@cache.clear
          end
          @@cache[symbol] = demangled
        end
        demangled
      end

      # Returns the number of cached demangled symbols.
      def self.cache_size : Int32
        @@mutex.synchronize { @@cache.size }
      end

      # Clears the demangling cache.
      def self.clear_cache : Nil
        @@mutex.synchronize { @@cache.clear }
      end

      private def self.demangle_internal(symbol : String, client : Transport::Base?) : String
        # Check if it's a Crystal mangled symbol (including PDB-escaped)
        if is_crystal_symbol?(symbol)
          return clean_crystal_symbol(symbol)
        end

        # If r2 client is available, try radare2's demangler
        if client && is_mangled_native?(symbol)
          begin
            res = client.cmd("?m #{symbol}").strip
            if !res.empty? && res != symbol && !res.includes?("unknown")
              return res
            end
          rescue
          end
        end

        # Fallback to cleaning leading underscores or returning symbol
        symbol
      end

      # Checks if symbol matches common Crystal mangled symbol conventions
      def self.is_crystal_symbol?(symbol : String) : Bool
        s = strip_r2_prefixes(symbol)

        s.starts_with?('*') ||
          s.starts_with?('~') ||
          s.includes?("::") ||
          s.includes?('#') ||
          s.starts_with?("__crystal_") ||
          s.includes?("~crystal_") ||
          s.includes?("Crystal::") ||
          s.includes?("_2A.") ||
          s.includes?(".3A.") ||
          s.includes?(".23.") ||
          s.includes?(".28.") ||
          (s.starts_with?("GC_") && !s.includes?("@@"))
      end

      # Checks if symbol looks like Itanium (_Z...) or MSVC (?...) mangled C++
      def self.is_mangled_native?(symbol : String) : Bool
        symbol.starts_with?("_Z") ||
          symbol.starts_with?("? ") ||
          symbol.starts_with?("?") ||
          symbol.starts_with?("_R") # Rust v0
      end

      # Strips common radare2 symbol prefixes (sym.imp., sym., pdb., sym.pdb.)
      def self.strip_r2_prefixes(symbol : String) : String
        s = symbol
        if s.starts_with?("sym.imp.")
          s = s[8..]
        elsif s.starts_with?("sym.pdb.")
          s = s[8..]
        elsif s.starts_with?("sym.")
          s = s[4..]
        elsif s.starts_with?("pdb.")
          s = s[4..]
        end
        s
      end

      # Decodes LLVM/MSVC PDB hex escapes such as:
      # _2A. -> *, .3A. -> :, .23. -> #, .28. -> (, .29. -> ), .3C. -> <, .3E. -> >, .20. -> ' ', etc.
      def self.decode_pdb_escapes(symbol : String) : String
        return symbol unless symbol.includes?('.') || symbol.includes?('_')

        # First decode _XX. at start of string
        res = symbol.gsub(/^(_[0-9A-Fa-f]{2}\.)/) do |match|
          hex = match[1..2]
          hex.to_i(16).chr.to_s rescue match
        end

        # Decode .XX. anywhere
        res = res.gsub(/\.([0-9A-Fa-f]{2})\./) do |match|
          hex = match[1..2]
          hex.to_i(16).chr.to_s rescue match
        end

        # Decode any remaining _XX. sequences
        res = res.gsub(/_([0-9A-Fa-f]{2})\./) do |match|
          hex = match[1..2]
          hex.to_i(16).chr.to_s rescue match
        end

        res
      end

      # Cleans Crystal mangled names for human-readable display
      def self.clean_crystal_symbol(symbol : String) : String
        s = strip_r2_prefixes(symbol)

        # Decode PDB escapes if present (.7E. = '~' for Crystal 1.23+ #17953 inherited owner separator, .40. = '@')
        if s.includes?("_2A.") || s.includes?(".3A.") || s.includes?(".23.") || s.includes?(".28.") || s.includes?(".3C.") || s.includes?(".7E.") || s.includes?(".7e.") || s.includes?(".40.")
          s = decode_pdb_escapes(s)
        end

        # Remove leading '*' or '~' used in Crystal internal symbols
        s = s.lstrip("*~")
        s
      end

      # Strips Crystal inherited method owner suffix (`SubType~SuperType` in Crystal 1.23+ #17953,
      # or legacy `SubType@SuperType` in older Crystal versions) to isolate `SubType`.
      private def self.strip_inherited_owner(class_name : String) : String
        tilde_idx = class_name.index('~')
        at_idx = class_name.index('@')
        sep_idx = if tilde_idx && at_idx
                    Math.min(tilde_idx, at_idx)
                  else
                    tilde_idx || at_idx
                  end
        sep_idx ? class_name[0...sep_idx] : class_name
      end

      # Parses a cleaned or mangled Crystal symbol into {class_name, method_name, is_instance_method}
      # Returns nil if the symbol cannot be decomposed into a Crystal class and method.
      def self.parse_crystal_method(symbol : String) : Tuple(String, String, Bool)?
        cleaned = clean_crystal_symbol(symbol)

        # Proc literals (`~procProc(...)~file.cr:line` / legacy `~procProc(...)@file.cr:line`) and
        # anonymous fun literals (`~fun_literal`) are closures, not class/instance methods.
        return nil if cleaned.starts_with?("fun_literal") || (cleaned.starts_with?("proc") && cleaned.includes?("Proc("))

        # Check for instance method separator '#'
        if hash_idx = cleaned.index('#')
          class_name = strip_inherited_owner(cleaned[0...hash_idx])
          method_name = cleaned[(hash_idx + 1)..]
          return {class_name, method_name, true} unless class_name.empty? || method_name.empty?
        end

        # Check for class/module method separator '::'
        # For class methods, find the '::' right before the method name
        # In Crystal, class names start with an uppercase letter, while methods start with lowercase/symbol/_/~
        parts = cleaned.split("::")
        if parts.size >= 2
          method_idx = parts.index { |p| p[0]?.try(&.ascii_lowercase?) || p.starts_with?('_') || p.starts_with?('[') || p.starts_with?('~') }
          if method_idx && method_idx > 0
            class_name = strip_inherited_owner(parts[0...method_idx].join("::"))
            method_name = parts[method_idx..].join("::")
            return {class_name, method_name, false} unless class_name.empty? || method_name.empty?
          else
            last_colon = cleaned.rindex("::")
            if last_colon
              class_name = strip_inherited_owner(cleaned[0...last_colon])
              method_name = cleaned[(last_colon + 2)..]
              return {class_name, method_name, false} unless class_name.empty? || method_name.empty?
            end
          end
        end

        nil
      end
    end
  end
end
