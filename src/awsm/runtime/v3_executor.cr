# Core WebAssembly runtime namespace with Wasm 3.0 execution extensions.
#
# ```
# store = Awsm::Runtime::Store.new
# executor = Awsm::Runtime::Executor.new(store)
# executor.tag_addrs = [0_u32]
# ```
module Awsm::Runtime
  # Reopened `Executor` implementing WebAssembly 3.0 instructions including
  # tail calls (`return_call*`), typed function references (`call_ref`, `br_on_null`),
  # exception handling (`throw`, `throw_ref`, `try_table`), and WasmGC (`0xFB`).
  #
  # ```
  # store = Awsm::Runtime::Store.new
  # executor = Awsm::Runtime::Executor.new(store)
  # executor.tag_addrs = [] of UInt32
  # ```
  class Executor
    # Instance tag address space (for Wasm 3.0 exception handling)
    property tag_addrs : Array(UInt32)? = nil

    # Pending tail call target (nil when normal execution)
    @tail_call : TailCallTarget? = nil

    # --- Tail Calls (Wasm 3.0) ---

    private def execute_return_call(instr : AST::ReturnCallInstruction) : Nil
      func_addr = if addrs = @function_addrs
                    raise Error::InvalidFunctionIndex.new(instr.func_idx) if instr.func_idx >= addrs.size
                    addrs[instr.func_idx]
                  else
                    instr.func_idx
                  end
      func = @store.function(func_addr)
      param_count = func.type.params.types.size
      args = Array(Value).new(param_count)
      param_count.times { args.unshift(@operand_stack.pop) }

      @tail_call = TailCallTarget.new(func_addr, args)
      # Unwind all blocks up to the current function frame
      @branch_depth = @control_stack.size - 1
    end

    private def execute_return_call_indirect(instr : AST::ReturnCallIndirectInstruction) : Nil
      table_addrs = @table_addrs || raise Error::InvalidTableIndex.new(instr.table_idx)
      raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
      table = @store.table(table_addrs[instr.table_idx])

      elem_idx = @operand_stack.pop_i32.unsafe_as(UInt32)
      raise Error::Trap.new("undefined element") if elem_idx >= table.size

      func_addr = table.get(elem_idx)
      raise Error::Trap.new("uninitialized element") if func_addr.nil?

      func = @store.function(func_addr)
      expected_type = @current_module.try { |m| m.types[instr.type_idx]? } || @store.type(instr.type_idx)
      unless func.type == expected_type
        raise Error::Trap.new("indirect call type mismatch")
      end

      param_count = func.type.params.types.size
      args = Array(Value).new(param_count)
      param_count.times { args.unshift(@operand_stack.pop) }

      @tail_call = TailCallTarget.new(func_addr, args)
      @branch_depth = @control_stack.size - 1
    end

    private def execute_call_ref(instr : AST::CallRefInstruction) : Nil
      ref_val = @operand_stack.pop
      raise Error::Trap.new("null function reference") if ref_val.is_null_ref?
      func_addr = ref_val.as_func_ref || raise Error::Trap.new("null function reference")
      func = @store.function(func_addr)

      param_count = func.type.params.types.size
      args = Array(Value).new(param_count)
      param_count.times { args.unshift(@operand_stack.pop) }

      results = call_function_instance(func, args)
      results.each { |r| @operand_stack.push(r) }
    end

    private def execute_return_call_ref(instr : AST::ReturnCallRefInstruction) : Nil
      ref_val = @operand_stack.pop
      raise Error::Trap.new("null function reference") if ref_val.is_null_ref?
      func_addr = ref_val.as_func_ref || raise Error::Trap.new("null function reference")
      func = @store.function(func_addr)

      param_count = func.type.params.types.size
      args = Array(Value).new(param_count)
      param_count.times { args.unshift(@operand_stack.pop) }

      @tail_call = TailCallTarget.new(func_addr, args)
      @branch_depth = @control_stack.size - 1
    end

    private def call_function_instance(func : Store::FunctionInstance, args : Array(Value)) : Array(Value)
      case func
      when Store::WasmFunction
        saved_locals = @locals
        saved_pc = @pc
        saved_branch_depth = @branch_depth
        saved_mem_addrs = @memory_addrs
        saved_table_addrs = @table_addrs
        saved_func_addrs = @function_addrs
        saved_tag_addrs = @tag_addrs
        saved_module = @current_module
        begin
          @branch_depth = nil
          if mems = func.memory_addrs
            @memory_addrs = mems
          end
          if tbls = func.table_addrs
            @table_addrs = tbls
          end
          if fns = func.function_addrs
            @function_addrs = fns
          end
          if mod = func.ast_module
            @current_module = mod
          end
          execute_function(func, args)
        ensure
          @locals = saved_locals
          @pc = saved_pc
          @branch_depth = saved_branch_depth
          @memory_addrs = saved_mem_addrs
          @table_addrs = saved_table_addrs
          @function_addrs = saved_func_addrs
          @tag_addrs = saved_tag_addrs
          @current_module = saved_module
        end
      when Store::HostFunction
        func.invoke(args)
      else
        raise "Unknown function type"
      end
    end

    # --- Typed Function References (Wasm 3.0) ---

    private def execute_br_on_null(instr : AST::BrOnNullInstruction) : Nil
      val = @operand_stack.pop
      if instr.opcode.br_on_null?
        if val.is_null_ref?
          perform_branch(instr.label_idx)
        else
          @operand_stack.push(val)
        end
      else # br_on_non_null
        unless val.is_null_ref?
          @operand_stack.push(val)
          perform_branch(instr.label_idx)
        end
      end
    end

    # --- Exception Handling (Wasm 3.0) ---

    private def execute_throw(instr : AST::ThrowInstruction) : Nil
      tag_addr = if addrs = @tag_addrs
                   raise Error::Trap.new("Invalid tag index: #{instr.tag_idx}") if instr.tag_idx >= addrs.size
                   addrs[instr.tag_idx]
                 else
                   instr.tag_idx
                 end
      tag = @store.tag(tag_addr)
      param_count = tag.type.params.types.size
      values = Array(Value).new(param_count)
      param_count.times { values.unshift(@operand_stack.pop) }
      exn_addr = @store.add_exn(ExnInstance.new(tag_addr, values))
      raise WasmThrownException.new(exn_addr)
    end

    private def execute_throw_ref : Nil
      val = @operand_stack.pop
      raise Error::Trap.new("null exception reference") if val.is_null_ref?
      exn_addr = val.as_exn_ref || raise Error::Trap.new("null exception reference")
      raise WasmThrownException.new(exn_addr)
    end

    private def execute_try_table(instr : AST::TryTableInstruction) : Nil
      arity = get_block_arity(instr.block_type, true)
      entry_stack_height = @operand_stack.size
      entry_control_height = @control_stack.size

      @control_stack.push(ControlFrame.new(
        kind: ControlFrame::Kind::Block,
        arity: arity,
        stack_height: entry_stack_height,
        continuation: instr.body.size
      ))

      saved_pc = @pc
      @pc = 0
      begin
        execute_block(instr.body)
        @control_stack.pop
        if bd = @branch_depth
          if bd == 0
            @branch_depth = nil
          else
            @branch_depth = bd - 1
          end
        end
      rescue thrown : WasmThrownException
        # Restore control stack to before this try_table frame
        while @control_stack.size > entry_control_height
          @control_stack.pop
        end
        @branch_depth = nil

        exn = @store.exn(thrown.exn_addr)
        matched_clause : AST::CatchClause? = nil

        instr.catches.each do |clause|
          case clause.kind
          when .catch?, .catch_ref?
            tidx = clause.tag_idx.not_nil!
            clause_tag_addr = if addrs = @tag_addrs
                                addrs[tidx]
                              else
                                tidx
                              end
            if exn.tag_addr == clause_tag_addr
              matched_clause = clause
              break
            end
          when .catch_all?, .catch_all_ref?
            matched_clause = clause
            break
          end
        end

        if clause = matched_clause
          # Unwind operand stack to entry height
          while @operand_stack.size > entry_stack_height
            @operand_stack.pop
          end
          # Push caught values / exnref as required by the catch clause
          case clause.kind
          when .catch?
            exn.values.each { |v| @operand_stack.push(v) }
          when .catch_ref?
            exn.values.each { |v| @operand_stack.push(v) }
            @operand_stack.push(Value.exn_ref(thrown.exn_addr))
          when .catch_all?
            # no values pushed
          when .catch_all_ref?
            @operand_stack.push(Value.exn_ref(thrown.exn_addr))
          end
          # Branch to target label (relative to enclosing block of try_table)
          perform_branch(clause.label_idx)
        else
          # Re-throw to outer handler
          raise thrown
        end
      ensure
        @pc = saved_pc
      end
    end

    # --- WasmGC (0xFB prefix, Wasm 3.0) ---

    private def default_storage_value(st : Types::StorageType) : Value
      case st
      when Types::PackedType
        Value.i32(0)
      when Types::RefType
        Value.null_ref
      when Types::ValueType
        default_value(st)
      else
        Value.i32(0)
      end
    end

    private def execute_gc_simple(instr : AST::GcSimpleInstruction) : Nil
      case instr.gc_opcode
      when .array_len?
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr_addr = ref_val.as_array_ref || raise Error::Trap.new("null array reference")
        @operand_stack.push(Value.i32(@store.gc_array(arr_addr).size.to_i32))
      when .ref_i31?
        val = @operand_stack.pop_i32
        @operand_stack.push(Value.i31_ref(val))
      when .i31_get_s?
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null i31 reference") if ref_val.is_null_ref?
        v = ref_val.as_i31_s || raise Error::Trap.new("null i31 reference")
        @operand_stack.push(Value.i32(v))
      when .i31_get_u?
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null i31 reference") if ref_val.is_null_ref?
        v = ref_val.as_i31_u || raise Error::Trap.new("null i31 reference")
        @operand_stack.push(Value.i32(v.unsafe_as(Int32)))
      when .any_convert_extern?
        val = @operand_stack.pop
        if val.is_null_ref?
          @operand_stack.push(Value.null_ref)
        else
          @operand_stack.push(val)
        end
      when .extern_convert_any?
        val = @operand_stack.pop
        if val.is_null_ref?
          @operand_stack.push(Value.extern_ref(nil))
        else
          @operand_stack.push(val)
        end
      else
        raise "Unimplemented simple GC instruction: #{instr.gc_opcode}"
      end
    end

    private def execute_gc_type(instr : AST::GcTypeInstruction) : Nil
      mod = @current_module || raise Error::Trap.new("No active module for GC type lookup")
      sub_type = mod.sub_types[instr.type_idx]? || raise Error::Trap.new("Invalid GC type index: #{instr.type_idx}")

      case instr.gc_opcode
      when .struct_new?
        st = sub_type.struct_type? || raise Error::Trap.new("Type #{instr.type_idx} is not a struct")
        fields = Array(Value).new(st.fields.size)
        st.fields.size.times { fields.unshift(@operand_stack.pop) }
        addr = @store.add_struct(GcStructInstance.new(instr.type_idx, fields))
        @operand_stack.push(Value.struct_ref(addr))
      when .struct_new_default?
        st = sub_type.struct_type? || raise Error::Trap.new("Type #{instr.type_idx} is not a struct")
        fields = st.fields.map { |f| default_storage_value(f.storage_type) }
        addr = @store.add_struct(GcStructInstance.new(instr.type_idx, fields))
        @operand_stack.push(Value.struct_ref(addr))
      when .array_new?
        len = @operand_stack.pop_i32.unsafe_as(UInt32)
        init_val = @operand_stack.pop
        elems = Array(Value).new(len.to_i32, init_val)
        addr = @store.add_array(GcArrayInstance.new(instr.type_idx, elems))
        @operand_stack.push(Value.array_ref(addr))
      when .array_new_default?
        at = sub_type.array_type? || raise Error::Trap.new("Type #{instr.type_idx} is not an array")
        len = @operand_stack.pop_i32.unsafe_as(UInt32)
        def_val = default_storage_value(at.element.storage_type)
        elems = Array(Value).new(len.to_i32, def_val)
        addr = @store.add_array(GcArrayInstance.new(instr.type_idx, elems))
        @operand_stack.push(Value.array_ref(addr))
      when .array_get?, .array_get_s?, .array_get_u?
        idx = @operand_stack.pop_i32.unsafe_as(UInt32)
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr = @store.gc_array(ref_val.as_array_ref.not_nil!)
        raise Error::Trap.new("out of bounds array access") if idx >= arr.size
        val = arr.elements[idx]
        if instr.gc_opcode.array_get_s? || instr.gc_opcode.array_get_u?
          at = sub_type.array_type?
          val = unpack_storage_value(val, at.try(&.element.storage_type), instr.gc_opcode.array_get_s?)
        end
        @operand_stack.push(val)
      when .array_set?
        val = @operand_stack.pop
        idx = @operand_stack.pop_i32.unsafe_as(UInt32)
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr = @store.gc_array(ref_val.as_array_ref.not_nil!)
        raise Error::Trap.new("out of bounds array access") if idx >= arr.size
        arr.elements[idx] = val
      when .array_fill?
        n = @operand_stack.pop_i32.unsafe_as(UInt32)
        val = @operand_stack.pop
        d = @operand_stack.pop_i32.unsafe_as(UInt32)
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr = @store.gc_array(ref_val.as_array_ref.not_nil!)
        raise Error::Trap.new("out of bounds array access") if d.to_u64 + n.to_u64 > arr.size.to_u64
        n.times { |i| arr.elements[d + i] = val }
      else
        raise "Unimplemented GC type instruction: #{instr.gc_opcode}"
      end
    end

    private def execute_gc_struct_field(instr : AST::GcStructFieldInstruction) : Nil
      mod = @current_module || raise Error::Trap.new("No active module for GC struct")
      sub_type = mod.sub_types[instr.type_idx]?
      st = sub_type.try(&.struct_type?)

      case instr.gc_opcode
      when .struct_get?, .struct_get_s?, .struct_get_u?
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null structure reference") if ref_val.is_null_ref?
        s = @store.gc_struct(ref_val.as_struct_ref.not_nil!)
        val = s.fields[instr.field_idx]
        if instr.gc_opcode.struct_get_s? || instr.gc_opcode.struct_get_u?
          ft = st.try { |t| t.fields[instr.field_idx]?.try(&.storage_type) }
          val = unpack_storage_value(val, ft, instr.gc_opcode.struct_get_s?)
        end
        @operand_stack.push(val)
      when .struct_set?
        val = @operand_stack.pop
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null structure reference") if ref_val.is_null_ref?
        s = @store.gc_struct(ref_val.as_struct_ref.not_nil!)
        s.fields[instr.field_idx] = val
      else
        raise "Unimplemented GC struct field instruction: #{instr.gc_opcode}"
      end
    end

    private def unpack_storage_value(val : Value, storage : Types::StorageType?, signed : Bool) : Value
      return val unless val.i32?
      raw = val.as_i32
      case storage
      when Types::PackedType::I8
        signed ? Value.i32(raw.to_i8!.to_i32) : Value.i32(raw & 0xFF)
      when Types::PackedType::I16
        signed ? Value.i32(raw.to_i16!.to_i32) : Value.i32(raw & 0xFFFF)
      else
        val
      end
    end

    private def execute_gc_array_new_fixed(instr : AST::GcArrayNewFixedInstruction) : Nil
      elems = Array(Value).new(instr.count.to_i32)
      instr.count.times { elems.unshift(@operand_stack.pop) }
      addr = @store.add_array(GcArrayInstance.new(instr.type_idx, elems))
      @operand_stack.push(Value.array_ref(addr))
    end

    private def execute_gc_array_copy(instr : AST::GcArrayCopyInstruction) : Nil
      n = @operand_stack.pop_i32.unsafe_as(UInt32)
      s = @operand_stack.pop_i32.unsafe_as(UInt32)
      src_ref = @operand_stack.pop
      d = @operand_stack.pop_i32.unsafe_as(UInt32)
      dst_ref = @operand_stack.pop
      raise Error::Trap.new("null array reference") if src_ref.is_null_ref? || dst_ref.is_null_ref?
      src = @store.gc_array(src_ref.as_array_ref.not_nil!)
      dst = @store.gc_array(dst_ref.as_array_ref.not_nil!)
      if s.to_u64 + n.to_u64 > src.size.to_u64 || d.to_u64 + n.to_u64 > dst.size.to_u64
        raise Error::Trap.new("out of bounds array access")
      end
      if d <= s
        n.times { |i| dst.elements[d + i] = src.elements[s + i] }
      else
        (n.to_i32 - 1).downto(0) { |i| dst.elements[d + i] = src.elements[s + i] }
      end
    end

    private def execute_gc_array_seg(instr : AST::GcArraySegInstruction) : Nil
      mod = @current_module || raise Error::Trap.new("No active module for GC array segment")
      sub_type = mod.sub_types[instr.type_idx]?
      at = sub_type.try(&.array_type?) || raise Error::Trap.new("Type #{instr.type_idx} is not an array")
      elem_storage = at.element.storage_type

      case instr.gc_opcode
      when .array_new_data?
        n = @operand_stack.pop_i32.unsafe_as(UInt32)
        offset = @operand_stack.pop_i32.unsafe_as(UInt32)
        seg = @store.data_segment(instr.seg_idx)
        elem_size = storage_byte_size(elem_storage)
        if seg.nil?
          raise Error::Trap.new("out of bounds memory access") if n > 0 || offset > 0
          addr = @store.add_array(GcArrayInstance.new(instr.type_idx, [] of Value))
          @operand_stack.push(Value.array_ref(addr))
          return
        end
        if offset.to_u64 + n.to_u64 * elem_size.to_u64 > seg.size.to_u64
          raise Error::Trap.new("out of bounds memory access")
        end
        elems = Array(Value).new(n.to_i32) do |i|
          decode_storage_from_bytes(seg, offset.to_i32 + i * elem_size, elem_storage)
        end
        addr = @store.add_array(GcArrayInstance.new(instr.type_idx, elems))
        @operand_stack.push(Value.array_ref(addr))
      when .array_init_data?
        n = @operand_stack.pop_i32.unsafe_as(UInt32)
        s = @operand_stack.pop_i32.unsafe_as(UInt32)
        d = @operand_stack.pop_i32.unsafe_as(UInt32)
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr = @store.gc_array(ref_val.as_array_ref.not_nil!)
        seg = @store.data_segment(instr.seg_idx)
        elem_size = storage_byte_size(elem_storage)
        if seg.nil?
          raise Error::Trap.new("out of bounds memory access") if n > 0 || s > 0
          raise Error::Trap.new("out of bounds array access") if d > arr.size
          return
        end
        if d.to_u64 + n.to_u64 > arr.size.to_u64 || s.to_u64 + n.to_u64 * elem_size.to_u64 > seg.size.to_u64
          raise Error::Trap.new("out of bounds memory access")
        end
        n.times do |i|
          arr.elements[d + i] = decode_storage_from_bytes(seg, s.to_i32 + i.to_i32 * elem_size, elem_storage)
        end
      when .array_new_elem?
        n = @operand_stack.pop_i32.unsafe_as(UInt32)
        offset = @operand_stack.pop_i32.unsafe_as(UInt32)
        seg = @store.elem_segment(instr.seg_idx)
        if seg.nil?
          raise Error::Trap.new("out of bounds table access") if n > 0 || offset > 0
          addr = @store.add_array(GcArrayInstance.new(instr.type_idx, [] of Value))
          @operand_stack.push(Value.array_ref(addr))
          return
        end
        if offset.to_u64 + n.to_u64 > seg.size.to_u64
          raise Error::Trap.new("out of bounds table access")
        end
        elems = Array(Value).new(n.to_i32) { |i| Value.func_ref(seg[offset + i]) }
        addr = @store.add_array(GcArrayInstance.new(instr.type_idx, elems))
        @operand_stack.push(Value.array_ref(addr))
      when .array_init_elem?
        n = @operand_stack.pop_i32.unsafe_as(UInt32)
        s = @operand_stack.pop_i32.unsafe_as(UInt32)
        d = @operand_stack.pop_i32.unsafe_as(UInt32)
        ref_val = @operand_stack.pop
        raise Error::Trap.new("null array reference") if ref_val.is_null_ref?
        arr = @store.gc_array(ref_val.as_array_ref.not_nil!)
        seg = @store.elem_segment(instr.seg_idx)
        if seg.nil?
          raise Error::Trap.new("out of bounds table access") if n > 0 || s > 0
          raise Error::Trap.new("out of bounds array access") if d > arr.size
          return
        end
        if d.to_u64 + n.to_u64 > arr.size.to_u64 || s.to_u64 + n.to_u64 > seg.size.to_u64
          raise Error::Trap.new("out of bounds table access")
        end
        n.times { |i| arr.elements[d + i] = Value.func_ref(seg[s + i]) }
      end
    end

    private def storage_byte_size(st : Types::StorageType) : Int32
      case st
      when Types::PackedType::I8                        then 1
      when Types::PackedType::I16                       then 2
      when Types::ValueType::I32, Types::ValueType::F32 then 4
      when Types::ValueType::I64, Types::ValueType::F64 then 8
      when Types::ValueType::V128                       then 16
      else                                                   4
      end
    end

    private def decode_storage_from_bytes(seg : Bytes, off : Int32, st : Types::StorageType) : Value
      case st
      when Types::PackedType::I8  then Value.i32(seg[off].to_i32)
      when Types::PackedType::I16 then Value.i32(IO::ByteFormat::LittleEndian.decode(UInt16, seg[off, 2]).to_i32)
      when Types::ValueType::I32  then Value.i32(IO::ByteFormat::LittleEndian.decode(Int32, seg[off, 4]))
      when Types::ValueType::I64  then Value.i64(IO::ByteFormat::LittleEndian.decode(Int64, seg[off, 8]))
      when Types::ValueType::F32  then Value.f32(IO::ByteFormat::LittleEndian.decode(Float32, seg[off, 4]))
      when Types::ValueType::F64  then Value.f64(IO::ByteFormat::LittleEndian.decode(Float64, seg[off, 8]))
      when Types::ValueType::V128 then Value.v128(V128.from_bytes(seg[off, 16]))
      else                             Value.i32(0)
      end
    end

    # Runtime subtype match for ref.test / ref.cast / br_on_cast
    private def ref_matches_heap_type?(val : Value, target : Types::HeapType, nullable : Bool) : Bool
      if val.is_null_ref?
        return nullable
      end
      if at = target.abstract_type
        case at
        when .any?    then val.kind.i31_ref? || val.kind.struct_ref? || val.kind.array_ref?
        when .eq?     then val.kind.i31_ref? || val.kind.struct_ref? || val.kind.array_ref?
        when .i31?    then val.kind.i31_ref?
        when .struct? then val.kind.struct_ref?
        when .array?  then val.kind.array_ref?
        when .func?   then val.kind.func_ref?
        when .extern? then val.kind.extern_ref?
        when .exn?    then val.kind.exn_ref?
        when .none?, .no_func?, .no_extern?, .no_exn?
          false
        else
          false
        end
      elsif target_idx = target.type_index
        actual_type_idx : UInt32? = case val.kind
        when .struct_ref?
          @store.gc_struct(val.as_struct_ref.not_nil!).type_idx
        when .array_ref?
          @store.gc_array(val.as_array_ref.not_nil!).type_idx
        else
          nil
        end
        return false unless actual_type_idx
        is_subtype_of?(actual_type_idx, target_idx)
      else
        false
      end
    end

    private def is_subtype_of?(actual_idx : UInt32, target_idx : UInt32) : Bool
      return true if actual_idx == target_idx
      mod = @current_module
      return false unless mod
      visited = Set(UInt32).new
      queue = [actual_idx]
      while !queue.empty?
        cur = queue.pop
        next if visited.includes?(cur)
        visited << cur
        if st = mod.sub_types[cur]?
          st.super_types.each do |sup|
            return true if sup == target_idx
            queue << sup
          end
        end
      end
      false
    end

    private def execute_gc_ref_cast(instr : AST::GcRefCastInstruction) : Nil
      val = @operand_stack.pop
      matched = ref_matches_heap_type?(val, instr.heap_type, instr.nullable?)
      case instr.gc_opcode
      when .ref_test?, .ref_test_null?
        @operand_stack.push(Value.i32(matched ? 1 : 0))
      when .ref_cast?, .ref_cast_null?
        raise Error::Trap.new("cast failure") unless matched
        @operand_stack.push(val)
      end
    end

    private def execute_gc_br_on_cast(instr : AST::GcBrOnCastInstruction) : Nil
      val = @operand_stack.pop
      matched = ref_matches_heap_type?(val, instr.target_type, instr.target_nullable?)
      @operand_stack.push(val)
      if instr.gc_opcode.br_on_cast?
        perform_branch(instr.label_idx) if matched
      else # br_on_cast_fail
        perform_branch(instr.label_idx) unless matched
      end
    end
  end
end
