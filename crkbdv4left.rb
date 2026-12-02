# Corne V4 (crkbd) keymap for PicoRuby R2P2 (femtoruby / picoruby-keyboard)
#
# Ported from the PRK Firmware keymap, reusing the split protocol of
# crkbd_v3_femtoruby.rb. Not tested on hardware yet.
#
# V4 is direct-wired (one GPIO per key, 23 keys per half). KeyboardMatrix
# supports at most 16 direct pins, so the keys are scanned and debounced
# in Ruby (CrkbdSplit::DirectScanner) and passed to Keyboard with
# inject_event. The whole keymap is one row of 46 keys.
#
# The same app runs on both halves. The half connected to USB becomes the
# master and is assumed to be the left half; the other half sends its key
# state to the master over a PIO UART on SPLIT_PIN.

require 'keyboard_matrix'
require 'gpio'
require 'machine'
require 'pio'

module CrkbdSplit
  # Keys per row on each half: 7, 7, 6 and 3 thumb keys
  ROW_LENGTHS = [7, 7, 6, 3]
  KEY_COUNT = 23
  SYNC = [0xA5, 0x5A]
  FRAME_SIZE = 7 # SYNC(2) + sequence(1) + mask(3) + checksum(1)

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

  def self.byte_from_pio_rx(word)
    (word >> 24) & 0xFF
  end

  def self.elapsed_ms(now_ms, then_ms)
    (now_ms - then_ms) & 0xFFFFFFFF
  end

  # Keymap index of each key on one half, in pin order.
  # Visual rows are left half followed by right half: 14, 14, 12, 6 keys.
  def self.key_indexes(side)
    indexes = []
    row_start = 0
    row = 0
    while row < ROW_LENGTHS.length
      length = ROW_LENGTHS[row]
      offset = side == :left ? 0 : length
      col = 0
      while col < length
        indexes << row_start + offset + col
        col += 1
      end
      row_start += length * 2
      row += 1
    end
    indexes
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

  # Scans one GPIO per key with per-key eager debounce
  # (same algorithm as keyboard_matrix.c). nil pins are skipped.
  class DirectScanner
    def initialize(pins, debounce_ms)
      @pins = pins
      @debounce_ms = debounce_ms
      @pressed = []
      @changed_at = []
      index = 0
      while index < pins.length
        @pressed << false
        @changed_at << 0
        GPIO.new(pins[index], GPIO::IN | GPIO::PULL_UP) if pins[index]
        index += 1
      end
    end

    # Returns [[key_index, pressed], ...] for debounced changes
    def scan(now_ms)
      events = []
      index = 0
      while index < @pins.length
        pin = @pins[index]
        if pin
          pressed = GPIO.read_at(pin) == 0
          if pressed != @pressed[index] &&
             @debounce_ms <= CrkbdSplit.elapsed_ms(now_ms, @changed_at[index])
            @pressed[index] = pressed
            @changed_at[index] = now_ms
            events << [index, pressed]
          end
        end
        index += 1
      end
      events
    end

    def mask
      mask = 0
      index = 0
      while index < @pressed.length
        mask |= (1 << index) if @pressed[index]
        index += 1
      end
      mask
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

  # Turns snapshots from the other half into [key_index, pressed] events.
  # Releases every remote key when no snapshot arrives for timeout_ms.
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

    def transitions(new_mask)
      events = []
      index = 0
      while index < CrkbdSplit::KEY_COUNT
        old_pressed = (@mask & (1 << index)) != 0
        new_pressed = (new_mask & (1 << index)) != 0
        events << [index, new_pressed] if old_pressed != new_pressed
        index += 1
      end
      events
    end
  end

  # Builds 6KRO HID reports, releasing keys by position
  class KeyReport
    def initialize(dual_role_indexes)
      @dual_role_indexes = dual_role_indexes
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
      position[0] == 0 && @dual_role_indexes.include?(position[1])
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

# Pins in keymap order (left to right on each row).
# Taken from the PRK keymap; not verified against the V4 schematic.
LEFT_PINS = [
  22, 20, 23, 26, 29,  0,  4,
  19, 18, 24, 27,  1,  2,  8,
  17, 16, 25, 28,  3,  9,
              14, 15, 11
]
# TODO: pin 19 appears twice (KC_SLASH and the KC_LGUI thumb key).
# 18 and 24 are unused on this half; check the schematic for the right one.
RIGHT_PINS = [
  25, 27,  1,  2,  3,  9,  8,
  23, 26, 28,  0,  4, 14, 11,
      22, 20, 29,  5, 19, 15,
      19, 17, 16
]

DEBOUNCE_MS = 15
SPLIT_PIN = 13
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

local_pins = side == :left ? LEFT_PINS : RIGHT_PINS
seen_pins = []
local_pins.each do |pin|
  puts "warning: pin #{pin} is used by more than one key" if seen_pins.include?(pin)
  seen_pins << pin
end

puts "Corne V4 side: #{side}"
puts "split pin=#{SPLIT_PIN} baud=#{SPLIT_BAUD}"

if side == :left
  require 'keyboard'
  require 'usb/hid'

  include USB::HID::Keycode
  include LayerKeycode

  KC_ZKHK = 0x94
  KC_LANG1 = 0x90
  KC_LANG2 = 0x91

  left_indexes = CrkbdSplit.key_indexes(:left)
  right_indexes = CrkbdSplit.key_indexes(:right)

  # Keymap indexes of the volume keys (KC_NO in the keymap)
  MEDIA_KEYS = {
    6 => USB::HID::MEDIA_VOLUME_UP,   # left row 0, inner column
    7 => USB::HID::MEDIA_VOLUME_DOWN  # right row 0, inner column
  }

  # The internal KeyboardMatrix scans nothing; keys come from inject_event
  kb = Keyboard.new([], [], keymap_rows: 1, keymap_cols: 46)
  kb.tap_threshold_ms = 150

  lower_spc = LT(2, USB::HID::Keycode::KC_SPACE)
  raise_ent = LT(1, USB::HID::Keycode::KC_ENTER)
  adjust = MO(3)
  spc_ctl = MT(USB::HID::Keycode::KC_LCTL, USB::HID::Keycode::KC_SPACE)

  # Rows: 7 + 7, 7 + 7, 6 + 6 and 3 + 3 thumb keys
  kb.layer do
    row KC_TAB,  KC_Q, KC_W, KC_E, KC_R, KC_T, KC_NO,     KC_NO,     KC_Y, KC_U, KC_I,     KC_O,   KC_P,      KC_BSLASH
    row KC_ZKHK, KC_A, KC_S, KC_D, KC_F, KC_G, KC_PGUP,   KC_PGDOWN, KC_H, KC_J, KC_K,     KC_L,   KC_SCOLON, KC_QUOTE
    row KC_LSFT, KC_Z, KC_X, KC_C, KC_V, KC_B,                       KC_N, KC_M, KC_COMMA, KC_DOT, KC_SLASH,  KC_EQUAL
    row KC_BSPACE, lower_spc, KC_LCTL,                               KC_LGUI, raise_ent, KC_RALT
  end

  kb.layer :raise do
    row KC_ESC,      S(KC_1),     S(KC_2),        S(KC_3),     S(KC_4), S(KC_5),     KC_NO, KC_NO, S(KC_6),     S(KC_7),   S(KC_8),  S(KC_9),  S(KC_0),     KC_BSLASH
    row S(KC_GRAVE), S(KC_COMMA), S(KC_LBRACKET), KC_LBRACKET, S(KC_9), KC_QUOTE,    KC_NO, KC_NO, KC_LEFT,     KC_DOWN,   KC_UP,    KC_RIGHT, S(KC_MINUS), S(KC_QUOTE)
    row KC_LSFT,     S(KC_DOT),   S(KC_RBRACKET), KC_RBRACKET, S(KC_0), S(KC_QUOTE),               S(KC_GRAVE), KC_BSLASH, KC_COMMA, KC_DOT,   KC_SLASH,    S(KC_EQUAL)
    row KC_LANG1, adjust, KC_LCTL,                                                                 KC_RGUI, raise_ent, KC_RALT
  end

  kb.layer :lower do
    row KC_ESC,  KC_1,      KC_2,           KC_3,        KC_4,    KC_5,        KC_NO, KC_NO, KC_6,  KC_7,  KC_8,  KC_9,  KC_0,        KC_BSLASH
    row KC_ZKHK, KC_NO,     KC_NO,          KC_NO,       S(KC_9), KC_QUOTE,    KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, S(KC_9),     S(KC_0)
    row KC_LSFT, S(KC_DOT), S(KC_RBRACKET), KC_RBRACKET, S(KC_0), S(KC_QUOTE),               KC_0,  KC_NO, KC_NO, KC_NO, KC_LBRACKET, KC_RBRACKET
    row KC_BSPACE, lower_spc, KC_LCTL,                                                       KC_RGUI, adjust, KC_LANG2
  end

  kb.layer :adjust do
    row KC_F1, KC_F2, KC_F3, KC_F4, KC_F5, KC_F6, KC_NO, KC_NO, KC_F7, KC_F8, KC_F9, KC_F10, KC_F11, KC_F12
    row KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO,  KC_NO,  KC_NO
    row KC_NO, KC_NO, KC_NO, KC_NO, KC_NO, KC_NO,               KC_NO, KC_NO, KC_NO, KC_NO,  KC_NO,  KC_NO
    row KC_BSPACE, adjust, KC_LCTL,                             spc_ctl, adjust, KC_NO
  end

  scanner = CrkbdSplit::DirectScanner.new(LEFT_PINS, DEBOUNCE_MS)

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
  # lower_spc, spc_ctl and raise_ent thumb keys
  key_report = CrkbdSplit::KeyReport.new([41, 43, 44])
  keyboard_reports = CrkbdSplit::KeyboardReportQueue.new
  rx_bytes = 0
  rx_packets = 0
  debug_at = Machine.board_millis

  kb.on_tick do |keyboard|
    now = Machine.board_millis
    scanner.scan(now).each do |index, pressed|
      keyboard.inject_event(0, left_indexes[index], pressed)
    end

    while received = split_rx.get_nonblocking
      rx_bytes += 1 if SPLIT_DEBUG
      packet = decoder.push(CrkbdSplit.byte_from_pio_rx(received))
      if packet
        rx_packets += 1 if SPLIT_DEBUG
        tracker.update(packet[:mask], now).each do |index, pressed|
          keyboard.inject_event(0, right_indexes[index], pressed)
        end
      end
    end
    tracker.expire(now, SPLIT_TIMEOUT_MS).each do |index, pressed|
      keyboard.inject_event(0, right_indexes[index], pressed)
    end
    keyboard_reports.flush_one(USB::HID)

    if SPLIT_DEBUG && CrkbdSplit.elapsed_ms(now, debug_at) >= 1000
      puts "split rx bytes=#{rx_bytes} packets=#{rx_packets} mask=#{tracker.mask}"
      debug_at = now
    end
  end

  kb.start do |event|
    media = MEDIA_KEYS[event[:col]]
    if media
      USB::HID.send_media(media) if event[:pressed]
    else
      modifier, keycodes = key_report.update(event)
      keyboard_reports.enqueue(modifier, keycodes)
    end
  end
else
  scanner = CrkbdSplit::DirectScanner.new(RIGHT_PINS, DEBOUNCE_MS)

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
    now = Machine.board_millis
    scanner.scan(now)
    mask = scanner.mask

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
