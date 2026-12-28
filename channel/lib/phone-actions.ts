/**
 * Actions Claude can trigger on the iPhone (`phone_action` tool):
 * timer, alarm, cancel timer, call, message, WhatsApp, interpreter, navigation, reminder,
 * save photo to the library, volume, location (also "remember where I parked").
 *
 * Every action is validated here via an allowlist. Calls, messages and navigation
 * are always confirmed by the user on the iPhone – Claude cannot trigger anything secretly.
 */

import { CLOCK_TIME, ISO_DATE, PHONE } from './patterns.ts'
import { cleanText } from './validate.ts'

export const PHONE_ACTIONS = [
  'timer', 'alarm', 'cancel_timer', 'call', 'message', 'whatsapp', 'navigate', 'reminder', 'save_photo', 'record_video', 'battery',
  'volume', 'interpret', 'location',
] as const
export type PhoneActionName = (typeof PHONE_ACTIONS)[number]

const MAX_TIMER_SECONDS = 86_400 // 24 hours
const MAX_LABEL_CHARS = 60
const MAX_CONTACT_CHARS = 80
const MAX_MESSAGE_CHARS = 1000
const MAX_DESTINATION_CHARS = 200
const MAX_REMINDER_CHARS = 200
export const MIN_VIDEO_SECONDS = 1
export const MAX_VIDEO_SECONDS = 60
const DEFAULT_VIDEO_SECONDS = 15
const MAX_VOLUME_PERCENT = 100
/** Languages the interpreter can listen to (Apple's speech recognition decides on the phone whether it has them) */
export const INTERPRETER_LANGUAGES = [
  'en-US', 'fr-FR', 'es-ES', 'it-IT', 'de-DE', 'pt-PT', 'nl-NL', 'pl-PL', 'ro-RO', 'hr-HR', 'el-GR', 'tr-TR',
  'ru-RU', 'uk-UA', 'ar-SA', 'he-IL', 'hi-IN', 'th-TH', 'vi-VN', 'zh-CN', 'ja-JP', 'ko-KR',
] as const

/** Means of transport for navigate (values as in the Google Maps URL) */
export const TRAVEL_MODES = ['driving', 'transit', 'walking', 'bicycling'] as const

/** Sanitised payload sent to the app (known fields only). */
export interface PhoneActionPayload {
  readonly action: PhoneActionName
  readonly duration_seconds?: number
  readonly time?: string
  readonly date?: string
  readonly label?: string
  readonly contact?: string
  readonly number?: string
  readonly text?: string
  readonly destination?: string
  readonly travel_mode?: string
  readonly volume_percent?: number
  readonly volume_change?: number
  readonly language?: string
}

/** Error with a message Claude can understand directly and relay to the user. */
export class PhoneActionError extends Error {
  constructor(message: string) {
    super(message)
    this.name = 'PhoneActionError'
  }
}

type Args = Readonly<Record<string, unknown>>

function optionalText(raw: unknown, max: number): string | undefined {
  return cleanText(raw, max) || undefined
}

function optionalInteger(name: string, raw: unknown, min: number, max: number): number | undefined {
  if (raw === undefined) return undefined
  const value = Number(raw)
  if (!Number.isInteger(value) || value < min || value > max) {
    throw new PhoneActionError(`${name} must be an integer between ${min} and ${max}`)
  }
  return value
}

function requireContactOrNumber(args: Args): Pick<PhoneActionPayload, 'contact' | 'number'> {
  const contact = optionalText(args.contact, MAX_CONTACT_CHARS)
  const rawNumber = typeof args.number === 'string' ? args.number.trim() : ''
  if (rawNumber && !PHONE.test(rawNumber)) throw new PhoneActionError('number is not a valid phone number')
  const number = rawNumber || undefined
  if (!contact && !number) throw new PhoneActionError('contact (name as spoken by the user) or number is required')
  return { contact, number }
}

const BUILDERS: Readonly<Record<PhoneActionName, (args: Args) => PhoneActionPayload>> = {
  timer: args => {
    const seconds = Number(args.duration_seconds)
    if (!Number.isInteger(seconds) || seconds < 1 || seconds > MAX_TIMER_SECONDS) {
      throw new PhoneActionError(`duration_seconds must be an integer between 1 and ${MAX_TIMER_SECONDS}`)
    }
    return { action: 'timer', duration_seconds: seconds, label: optionalText(args.label, MAX_LABEL_CHARS) }
  },
  alarm: args => {
    const time = typeof args.time === 'string' ? args.time.trim() : ''
    if (!CLOCK_TIME.test(time)) throw new PhoneActionError('time must be given in the format HH:MM (24 h)')
    return { action: 'alarm', time, label: optionalText(args.label, MAX_LABEL_CHARS) }
  },
  cancel_timer: args => ({ action: 'cancel_timer', label: optionalText(args.label, MAX_LABEL_CHARS) }),
  call: args => ({ action: 'call', ...requireContactOrNumber(args) }),
  message: args => {
    const text = optionalText(args.text, MAX_MESSAGE_CHARS)
    if (!text) throw new PhoneActionError('text is required')
    return { action: 'message', ...requireContactOrNumber(args), text }
  },
  whatsapp: args => ({ action: 'whatsapp', ...requireContactOrNumber(args), text: optionalText(args.text, MAX_MESSAGE_CHARS) }),
  interpret: args => {
    const language = INTERPRETER_LANGUAGES.find(code => code === args.language)
    if (!language) throw new PhoneActionError(`language must be one of ${INTERPRETER_LANGUAGES.join(', ')}`)
    return { action: 'interpret', language }
  },
  navigate: args => {
    const destination = optionalText(args.destination, MAX_DESTINATION_CHARS)
    if (!destination) throw new PhoneActionError('destination is required')
    const mode = TRAVEL_MODES.find(m => m === args.travel_mode)
    if (args.travel_mode !== undefined && !mode) throw new PhoneActionError(`travel_mode must be one of ${TRAVEL_MODES.join(', ')}`)
    return { action: 'navigate', destination, travel_mode: mode }
  },
  reminder: args => {
    const text = optionalText(args.text, MAX_REMINDER_CHARS)
    if (!text) throw new PhoneActionError('text (what to be reminded of) is required')
    const time = typeof args.time === 'string' ? args.time.trim() : ''
    const date = typeof args.date === 'string' ? args.date.trim() : ''
    if (time && !CLOCK_TIME.test(time)) throw new PhoneActionError('time must be given in the format HH:MM (24 h)')
    if (date && !ISO_DATE.test(date)) throw new PhoneActionError('date must be given in the format YYYY-MM-DD')
    return { action: 'reminder', text, time: time || undefined, date: date || undefined }
  },
  save_photo: () => ({ action: 'save_photo' }),
  battery: () => ({ action: 'battery' }),
  volume: args => {
    const percent = optionalInteger('volume_percent', args.volume_percent, 0, MAX_VOLUME_PERCENT)
    const change = optionalInteger('volume_change', args.volume_change, -MAX_VOLUME_PERCENT, MAX_VOLUME_PERCENT)
    if (percent !== undefined && change !== undefined) throw new PhoneActionError('give either volume_percent or volume_change, not both')
    return { action: 'volume', volume_percent: percent, volume_change: change }
  },
  record_video: args => {
    const seconds = args.duration_seconds === undefined ? DEFAULT_VIDEO_SECONDS : Number(args.duration_seconds)
    if (!Number.isInteger(seconds) || seconds < MIN_VIDEO_SECONDS || seconds > MAX_VIDEO_SECONDS) {
      throw new PhoneActionError(`duration_seconds must be an integer between ${MIN_VIDEO_SECONDS} and ${MAX_VIDEO_SECONDS}`)
    }
    return { action: 'record_video', duration_seconds: seconds }
  },
  location: args => ({ action: 'location', label: optionalText(args.label, MAX_LABEL_CHARS) }),
}

function isPhoneAction(raw: unknown): raw is PhoneActionName {
  return PHONE_ACTIONS.some(a => a === raw)
}

/** Validates the tool arguments and returns the sanitised payload for the app. */
export function buildPhoneAction(args: Args): PhoneActionPayload {
  if (!isPhoneAction(args.action)) throw new PhoneActionError(`action must be one of ${PHONE_ACTIONS.join(', ')}`)
  return BUILDERS[args.action](args)
}

export const PHONE_ACTION_TOOL = {
  name: 'phone_action',
  description: [
    "Do something on the user's iPhone: set a timer or alarm, cancel timers, start a phone call,",
    'prepare a text message, start navigation, add a reminder (iOS Reminders app), save the last photo',
    'to the photo library (save_photo – when the user says "mach ein Foto" / "speicher das Foto"),',
    'read the battery level of the glasses and the estimated time left (battery – "how much battery do the glasses have?", "how long will they last?"),',
    'set the volume (volume – "volume to maximum" → volume_percent 100, "louder" / "plus fort" → volume_change 20,',
    '"quieter" → volume_change -20; without both it only reads the current volume),',
    'open a WhatsApp chat (whatsapp – contact or number, optional text; the user sends or taps the call button themselves,',
    'an app cannot start a WhatsApp call), listen to ONE sentence of another person in another language (interpret, language),',
    'record a video with the glasses and save it to the photo library (record_video – "film this" / "filme",',
    `duration_seconds ${MIN_VIDEO_SECONDS}–${MAX_VIDEO_SECONDS}, default ${DEFAULT_VIDEO_SECONDS}; with sound),`,
    'or get the current location (location – "wo bin ich?"; with label it is also remembered, e.g.',
    'label "Auto geparkt" for "merk dir, wo ich geparkt habe"; navigate back later with the stored address).',
    'navigate opens Google Maps with guidance (Apple Maps only if Google Maps is not installed). Set travel_mode only if the user said',
    'how they travel ("à pied" → walking, "en métro" → transit); otherwise omit it: the iPhone then asks by car, public transport or on foot.',
    'With travel_mode the user starts it with "Start route" in the app or by saying just "yes".',
    'For call/message pass the contact name exactly as the user said it (e.g. "Mama") – the phone looks',
    'it up locally, contacts never leave the phone. Calls, messages and navigation are always confirmed',
    'by the user on the phone. The result tells you whether it worked.',
  ].join(' '),
  inputSchema: {
    type: 'object',
    properties: {
      action: { type: 'string', enum: [...PHONE_ACTIONS] },
      duration_seconds: { type: 'integer', description: `timer: duration in seconds (1–86400); record_video: video length in seconds (${MIN_VIDEO_SECONDS}–${MAX_VIDEO_SECONDS})` },
      time: { type: 'string', description: 'alarm/reminder: local time HH:MM (24 h); alarm = next occurrence' },
      date: { type: 'string', description: 'reminder: day as YYYY-MM-DD (omit for today/next occurrence of time)' },
      label: { type: 'string', description: 'timer/alarm: short name, e.g. "Nudeln"; cancel_timer: which one (empty = all); location: name to remember the place by' },
      contact: { type: 'string', description: 'call/message/whatsapp: contact name as spoken by the user' },
      number: { type: 'string', description: 'call/message/whatsapp: phone number, only if the user said one' },
      text: { type: 'string', description: 'message/whatsapp: the message text; reminder: what to remind of' },
      destination: { type: 'string', description: 'navigate: address or place' },
      travel_mode: { type: 'string', enum: [...TRAVEL_MODES], description: 'navigate: means of transport, only if the user said it' },
      language: { type: 'string', enum: [...INTERPRETER_LANGUAGES], description: 'interpret: language the other person speaks' },
      volume_percent: { type: 'integer', description: 'volume: new volume in percent (0–100)' },
      volume_change: { type: 'integer', description: 'volume: change relative to the current volume in percentage points (-100 to 100)' },
    },
    required: ['action'],
  },
} as const
