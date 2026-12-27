import type { Route } from './routes'

export interface User {
  name: string
  username: string
  avatar?: string
  admin?: boolean
}
export interface ShellState extends Route {
  user: User
  dark: boolean
  online: boolean
  unread: number
  chatUnread: number
  date: string
  drawer: boolean
  setDrawer: (open: boolean) => void
}
export interface Notice {
  id: string
  event: string
  title: string
  created: number
  seen: boolean
  record_id?: string
}
export type AuthMode = 'login' | 'join' | 'setup'
export interface AuthProps {
  mode: AuthMode
  needsToken: boolean
  submit: (data: Record<string, FormDataEntryValue>) => Promise<void>
}
export const actions = [
  ['post','发动态','rose','edit'], ['photo','传照片','sky','photo'],
  ['mood','记心情','amber','smile'], ['diary','写日记','indigo','book'],
  ['surprise','留惊喜','purple','gift'], ['ledger','记一笔','emerald','transfer']
] as const
