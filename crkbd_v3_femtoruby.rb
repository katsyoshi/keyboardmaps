# Corne V3 (crkbd) keymap for PicoRuby R2P2 (femtoruby / picoruby-keyboard)
#
# Reconstructed from the /home/app.mrb bytecode found on the device
# (build "v3-uart-stop-v2"); the original source was lost.
# Local variable names come from the bytecode's LVAR section.
# debounce_ms was raised from the default 5 to 15 on both halves
# to fix key chattering.
#
# The same app runs on both halves. The half connected to USB becomes
# the left (master) side; the other half scans its matrix and sends
# snapshots to the master over a PIO UART on SPLIT_PIN.

require 'keyboard_matrix'
require 'gpio'
require 'machine'
require 'pio'

module CrkbdSplit
  ROWS = 4
  HALF_COLS = 6
  KEY_COUNT = ROWS * HALF_COLS
  SYNC = [0xA5, 0x5A]
  FRAME_SIZE = 7 # SYNC(2) + sequence(1) + mask(3) + checksum(1)

  # Blank the WS2812 LEDs on GPIO 0 (6 underglow + 21 backlight)
  def self.turn_off_leds
    program = PIO.asm(side_set: 1) do
      wrap_target
      label :bitloop
      out :x, 1, side: 0, delay: 2
      jmp :do_zero, cond: :not_x, side: 1, delay: 1
      jmp :bitloop, side: 1, delay: 4
      label :do_zero
      nop side: 0, delay: 4
      wrap
    end
    leds = PIO::StateMachine.new(
      pio: PIO::PIO0,
      sm: 1,
      program: program,
      freq: 8_000_000,
      sideset_pins: 0,
      out_shift_right: false,
      out_shift_autopull: true,
      out_shift_threshold: 24,
      fifo_join: PIO::FIFO_JOIN_TX
    )
    leds.start
    leds.put_buffer(Array.new(27, 0))
    sleep_ms 2
    leds.stop
    GPIO.new(0, GPIO::OUT)
    GPIO.write_at(0, 0)
  end

  def self.snapshot_bytes(mask, sequence)
    bytes = [
      SYNC[0],
      SYNC[1],
      sequence & 0xFF,
      mask & 0xFF,
      (mask >> 8) & 0xFF,
      (mask >> 16) & 0xFF
    ]
    checksum = 0
    index = 2
    while index < bytes.length
      checksum ^= bytes[index]
      index += 1
    end
    bytes << checksum
  end

  def self.mask_from_pressed(pressed)
    mask = 0
    row = 0
    while row < ROWS
      col = 0
      while col < HALF_COLS
        mask |= (1 << (row * HALF_COLS + col)) if pressed[[row, col]]
        col += 1
      end
      row += 1
    end
    mask
  end

  def self.byte_from_pio_rx(word)
    (word >> 24) & 0xFF
  end

  def self.elapsed_ms(now_ms, then_ms)
    (now_ms - then_ms) & 0xFFFFFFFF
  end

  # 8N1 UART receiver, 8 cycles per bit
  def self.rx_program
    PIO.asm do
      wrap_target
      label :start
      wait 0, :pin, 0
      mov :isr, :null
      set :x, 7, delay: 9
      label :sample_bit
      in_ :pins, 1
      jmp :sample_bit, cond: :x_dec, delay: 6
      jmp :valid_stop, cond: :pin
      wait 1, :pin, 0
      jmp :start
      label :valid_stop
      push block: true
      wrap
    end
  end

  # 8N1 UART transmitter, 8 cycles per bit
  def self.tx_program
    PIO.asm do
      wrap_target
      set :pins, 1, delay: 7
      pull block: true
      set :x, 7
      set :pins, 0, delay: 7
      label :send_bit
      out :pins, 1
      jmp :send_bit, cond: :x_dec, delay: 6
      wrap
    end
  end

  class MatrixSnapshot
    def initialize(matrix)
      @matrix = matrix
      @pressed = {}
      row = 0
      while row < CrkbdSplit::ROWS
        col = 0
        while col < CrkbdSplit::HALF_COLS
          @pressed[[row, col]] = false
          col += 1
        end
        row += 1
      end
    end

    def scan
      if event = @matrix.scan
        @pressed[[event[:row], event[:col]]] = event[:pressed]
      end
      CrkbdSplit.mask_from_pressed(@pressed)
    end
  end

  class Decoder
    def initialize
      @bytes = []
    end

    def push(byte)
      byte &= 0xFF
      @bytes << byte
      while 2 <= @bytes.length
        unless @bytes[0] == CrkbdSplit::SYNC[0] && @bytes[1] == CrkbdSplit::SYNC[1]
          @bytes.shift
          next
        end
        return nil if @bytes.length < CrkbdSplit::FRAME_SIZE

        checksum = 0
        index = 2
        while index < CrkbdSplit::FRAME_SIZE - 1
          checksum ^= @bytes[index]
          index += 1
        end
        if checksum == @bytes[CrkbdSplit::FRAME_SIZE - 1]
          packet = {
            sequence: @bytes[2],
            mask: @bytes[3] | (@bytes[4] << 8) | (@bytes[5] << 16)
          }
          CrkbdSplit::FRAME_SIZE.times { @bytes.shift }
          return packet
        end
        @bytes.shift
      end
      nil
    end
  end

  # Turns snapshots from the right half into press/release events.
  # Releases every right-half key when no snapshot arrives for timeout_ms.
  class Tracker
    attr_reader :mask

    def initialize
      @mask = 0
      @last_update_ms = nil
    end

    def update(mask, now_ms)
      mask &= (1 << CrkbdSplit::KEY_COUNT) - 1
      events = transitions(mask)
      @mask = mask
      @last_update_ms = now_ms
      events
    end

    def expire(now_ms, timeout_ms)
      return [] if @last_update_ms.nil?
      return [] if CrkbdSplit.elapsed_ms(now_ms, @last_update_ms) <= timeout_ms

      events = transitions(0)
      @mask = 0
      @last_update_ms = nil
      events
    end

    private

    # Right-half columns are mirrored into keymap columns 6..11
    def transitions(new_mask)
      events = []
      index = 0
      while index < CrkbdSplit::KEY_COUNT
        old_pressed = (@mask & (1 << index)) != 0
        new_pressed = (new_mask & (1 << index)) != 0
        if old_pressed != new_pressed
          events << [
            index / CrkbdSplit::HALF_COLS,
            CrkbdSplit::HALF_COLS * 2 - 1 - index % CrkbdSplit::HALF_COLS,
            new_pressed
          ]
        end
        index += 1
      end
      events
    end
  end

  # Builds 6KRO HID reports, releasing keys by position
  class KeyReport
    def initialize
      @held = {}
      @order = []
      @tap_positions = {}
      @modifier = 0
    end

    def update(event)
      position = [event[:row], event[:col]]
      keycode = event[:keycode]
      preserve_modifier = false
      if event[:pressed]
        if keycode && keycode != 0
          @held[position] = keycode
          @order.delete_if { |held_position| held_position == position }
          @order << position
          if dual_role_position?(position)
            @tap_positions[position] = true
            preserve_modifier = true
          end
        end
      else
        @held.delete(position)
        @order.delete_if { |held_position| held_position == position }
        if keycode == 0 && @tap_positions[position]
          @tap_positions.delete(position)
          preserve_modifier = true
        end
      end
      @modifier = event[:modifier] || 0 unless preserve_modifier

      keycodes = []
      index = @order.length - 1
      while 0 <= index && keycodes.length < 6
        held_keycode = @held[@order[index]]
        if held_keycode && held_keycode != 0 && !keycodes.include?(held_keycode)
          keycodes << held_keycode
        end
        index -= 1
      end
      keycodes << 0 if keycodes.empty?
      [@modifier, keycodes]
    end

    private

    # Thumb keys with tap/hold behavior (LT / MT)
    def dual_role_position?(position)
      position[0] == 3 && (position[1] == 4 || position[1] == 6 || position[1] == 7)
    end
  end

  class KeyboardReportQueue
    def initialize
      @queue = []
    end

    def enqueue(modifier, keycodes)
      @queue << ([modifier] + keycodes)
    end

    def flush_one(hid)
      return false if @queue.empty?
      return false unless hid.keyboard_send(*@queue[0])

      @queue.shift
      true
    end
  end
end

CRKBD_SIDE = :auto # :auto, :left or :right
ROW_PINS = [4, 5, 6, 7]
COL_PINS = [29, 28, 27, 26, 18, 20]
SPLIT_PIN = 1
SPLIT_BAUD = 9600
SPLIT_TIMEOUT_MS = 250
SPLIT_SNAPSHOT_MS = 50
SPLIT_DEBUG = false
USB_ROLE_WAIT_MS = 2000

GPIO.new(SPLIT_PIN, GPIO::IN | GPIO::PULL_UP)

if CRKBD_SIDE == :auto
  role_started_at = Machine.board_millis
  side = nil
  while side.nil? && CrkbdSplit.elapsed_ms(Machine.board_millis, role_started_at) < USB_ROLE_WAIT_MS
    side = :left if Machine.tud_mounted?
    break if side

    Machine.tud_task
    sleep_ms 10
  end
  side ||= Machine.tud_mounted? ? :left : :right
else
  unless CRKBD_SIDE == :left || CRKBD_SIDE == :right
    raise 'CRKBD_SIDE must be :auto, :left, or :right'
  end

  side = CRKBD_SIDE
end

CrkbdSplit.turn_off_leds
puts "Corne V3 side: #{side}"
puts "split build: v3-uart-stop-v2 pin=#{SPLIT_PIN} baud=#{SPLIT_BAUD}"

if SPLIT_DEBUG
  clock_bytes = Machine.read_memory(0x400080A8, 4).bytes # CLOCKS SLEEP_EN0
  puts "split PIO idle clocks: #{(clock_bytes[1] & 0x30) == 0x30 ? 'on' : 'off'}"
end

if side == :left
  require 'keyboard'
  require 'usb/hid'

  include USB::HID::Keycode
  include LayerKeycode

  KC_ZKHK = 0x94
  KC_LANG1 = 0x90
  KC_LANG2 = 0x91

  kb = Keyboard.new(ROW_PINS, COL_PINS, keymap_cols: 12, debounce_ms: 15)
  kb.tap_threshold_ms = 150

  lower_spc = LT(2, USB::HID::Keycode::KC_SPACE)
  raise_ent = LT(1, USB::HID::Keycode::KC_ENTER)
  adjust = MO(3)
  spc_ctl = MT(USB::HID::Keycode::KC_LCTL, USB::HID::Keycode::KC_SPACE)

  kb.layer do
    row KC_TAB,   KC_Q, KC_W, KC_E, KC_R,      KC_T,      KC_Y,    KC_U,      KC_I,     KC_O,   KC_P,      KC_MINUS
    row KC_GRAVE, KC_A, KC_S, KC_D, KC_F,      KC_G,      KC_H,    KC_J,      KC_K,     KC_L,   KC_SCOLON, KC_QUOTE
    row KC_LSFT,  KC_Z, KC_X, KC_C, KC_V,      KC_B,      KC_N,    KC_M,      KC_COMMA, KC_DOT, KC_SLASH,  KC_EQUAL
    row KC_NO,    KC_NO, KC_NO, KC_BSPACE, lower_spc, KC_LCTL, KC_RGUI, raise_ent, KC_RALT, KC_NO, KC_NO, KC_NO
  end

  kb.layer :raise do
    row KC_ESC,      S(KC_1),     S(KC_2),         S(KC_3),     S(KC_4), S(KC_5),     S(KC_6),     S(KC_7),   S(KC_8),  S(KC_9),     S(KC_0),     KC_BSLASH
    row S(KC_GRAVE), S(KC_COMMA), S(KC_LBRACKET),  KC_LBRACKET, S(KC_9), KC_QUOTE,    KC_LEFT,     KC_DOWN,   KC_UP,    KC_RIGHT,    S(KC_MINUS), S(KC_QUOTE)
    row KC_LSFT,     S(KC_DOT),   S(KC_RBRACKET),  KC_RBRACKET, S(KC_0), S(KC_QUOTE), S(KC_GRAVE), KC_BSLASH, KC_COMMA, KC_DOT,      KC_SLASH,    S(KC_EQUAL)
    row KC_NO,       KC_NO,       KC_NO,           KC_LANG1,    adjust,  KC_LCTL,     KC_RGUI,     raise_ent, KC_RALT,  KC_NO,       KC_NO,       KC_NO
  end

  kb.layer :lower do
    row KC_ESC,  KC_1,      KC_2,           KC_3,        KC_4,      KC_5,        KC_6,    KC_7,   KC_8,    KC_9,  KC_0,        KC_BSLASH
    row KC_ZKHK, KC_NO,     KC_NO,          KC_NO,       S(KC_9),   KC_QUOTE,    KC_NO,   KC_NO,  KC_NO,   KC_NO, S(KC_9),     S(KC_0)
    row KC_LSFT, S(KC_DOT), S(KC_RBRACKET), KC_RBRACKET, S(KC_0),   S(KC_QUOTE), KC_0,    KC_NO,  KC_NO,   KC_NO, KC_LBRACKET, KC_RBRACKET
    row KC_NO,   KC_NO,     KC_NO,          KC_BSPACE,   lower_spc, KC_LCTL,     KC_RGUI, adjust, KC_LANG2, KC_NO, KC_NO,      KC_NO
  end

  kb.layer :adjust do
    row KC_F1, KC_F2, KC_F3, KC_F4,     KC_F5,  KC_F6,   KC_F7,   KC_F8,  KC_F9, KC_F10, KC_F11, KC_F12
    row KC_NO, KC_NO, KC_NO, KC_NO,     KC_NO,  KC_NO,   KC_NO,   KC_NO,  KC_NO, KC_NO,  KC_NO,  KC_NO
    row KC_NO, KC_NO, KC_NO, KC_NO,     KC_NO,  KC_NO,   KC_NO,   KC_NO,  KC_NO, KC_NO,  KC_NO,  KC_NO
    row KC_NO, KC_NO, KC_NO, KC_BSPACE, adjust, KC_LCTL, spc_ctl, adjust, KC_NO, KC_NO,  KC_NO,  KC_NO
  end

  GPIO.new(SPLIT_PIN, GPIO::IN | GPIO::PULL_UP | GPIO::ALT, 6) # ALT 6 = PIO0
  split_rx = PIO::StateMachine.new(
    pio: PIO::PIO0,
    sm: 0,
    program: CrkbdSplit.rx_program,
    freq: SPLIT_BAUD * 8,
    in_pins: SPLIT_PIN,
    jmp_pin: SPLIT_PIN,
    in_shift_right: true,
    in_shift_autopush: false,
    in_shift_threshold: 8,
    fifo_join: PIO::FIFO_JOIN_RX
  )
  split_rx.start

  decoder = CrkbdSplit::Decoder.new
  tracker = CrkbdSplit::Tracker.new
  key_report = CrkbdSplit::KeyReport.new
  keyboard_reports = CrkbdSplit::KeyboardReportQueue.new
  rx_bytes = 0
  rx_packets = 0
  rx_sample = []
  debug_at = Machine.board_millis

  kb.on_tick do |keyboard|
    now = Machine.board_millis
    while received = split_rx.get_nonblocking
      rx_bytes += 1 if SPLIT_DEBUG
      byte = CrkbdSplit.byte_from_pio_rx(received)
      rx_sample << byte if SPLIT_DEBUG && rx_sample.length < 24
      packet = decoder.push(byte)
      if packet
        rx_packets += 1 if SPLIT_DEBUG
        tracker.update(packet[:mask], now).each do |row_index, col_index, pressed|
          keyboard.inject_event(row_index, col_index, pressed)
        end
      end
    end
    tracker.expire(now, SPLIT_TIMEOUT_MS).each do |row_index, col_index, pressed|
      keyboard.inject_event(row_index, col_index, pressed)
    end
    keyboard_reports.flush_one(USB::HID)

    if SPLIT_DEBUG && CrkbdSplit.elapsed_ms(now, debug_at) >= 1000
      puts "split rx bytes=#{rx_bytes} packets=#{rx_packets} mask=#{tracker.mask}"
      puts "split rx sample=#{rx_sample} pin=#{GPIO.read_at(SPLIT_PIN)}"
      rx_sample.clear
      debug_at = now
    end
  end

  kb.start do |event|
    modifier, keycodes = key_report.update(event)
    keyboard_reports.enqueue(modifier, keycodes)
  end
else
  matrix = KeyboardMatrix.new(ROW_PINS, COL_PINS)
  matrix.debounce_ms = 15
  snapshot = CrkbdSplit::MatrixSnapshot.new(matrix)

  GPIO.new(SPLIT_PIN, GPIO::OUT)
  GPIO.write_at(SPLIT_PIN, 1)
  split_tx = PIO::StateMachine.new(
    pio: PIO::PIO0,
    sm: 0,
    program: CrkbdSplit.tx_program,
    freq: SPLIT_BAUD * 8,
    out_pins: SPLIT_PIN,
    out_pin_count: 1,
    set_pins: SPLIT_PIN,
    set_pin_count: 1,
    out_shift_right: true,
    out_shift_autopull: false,
    out_shift_threshold: 8
  )
  split_tx.start

  tx_bytes = []
  sequence = 0
  last_mask = nil
  last_snapshot_at = nil
  sent_bytes = 0
  debug_at = Machine.board_millis

  while true
    mask = snapshot.scan
    now = Machine.board_millis

    # Send on change, and every SPLIT_SNAPSHOT_MS as a keep-alive
    if last_mask != mask || last_snapshot_at.nil? ||
       CrkbdSplit.elapsed_ms(now, last_snapshot_at) >= SPLIT_SNAPSHOT_MS
      CrkbdSplit.snapshot_bytes(mask, sequence).each { |byte| tx_bytes << byte }
      sequence = (sequence + 1) & 0xFF
      last_mask = mask
      last_snapshot_at = now
    end

    while !tx_bytes.empty? && split_tx.put_nonblocking(tx_bytes[0])
      tx_bytes.shift
      sent_bytes += 1 if SPLIT_DEBUG
    end

    if SPLIT_DEBUG && CrkbdSplit.elapsed_ms(now, debug_at) >= 1000
      puts "split tx bytes=#{sent_bytes} mask=#{mask} queued=#{tx_bytes.length}"
      debug_at = now
    end

    sleep_ms 1
  end
end
