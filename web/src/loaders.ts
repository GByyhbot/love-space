import type { Route } from './routes'

type Context = Route & {
  admin: boolean
  date: string
  week: number
  kinds: string[]
}
type Read = (path: string) => Promise<unknown>

// Read a snapshot instead of consulting mutable global navigation after each await.
// The caller commits the whole patch only if the originating view is still active.
export async function loadPageData(ctx: Context, read: Read): Promise<Record<string, unknown>> {
  switch (ctx.page) {
    case 'channels': {
      const [channels,deliveries,webpush] = await Promise.all([
        read('/channels'), read('/deliveries'), read('/webpush')
      ])
      return {channels,deliveries,webpush}
    }
    case 'settings':
      return ctx.admin ? {storage: await read('/storage').catch(() => null)} : {}
    case 'backups': {
      if (!ctx.admin) return {}
      const [backups,storage] = await Promise.all([
        read('/backups').catch(() => []), read('/storage').catch(() => null)
      ])
      return {backups,storage}
    }
    case 'personal':
      return ctx.tab === 'trash' ? {trash: await read('/records?trash=true&kind='+ctx.kinds.join(','))} : {}
    case 'imports':
    case 'importdetail':
      return {imports: await read('/imports')}
    case 'dashboard':
      return {dashboard: await read('/dashboard')}
    case 'weekly':
      return {weekly: await read('/weekly?offset='+ctx.week)}
    case 'on-this-day':
      return {otdData: await read('/on-this-day?date='+encodeURIComponent(ctx.date)).catch(() => [])}
    case 'yearbook':
      return {yearbookData: await read('/yearbook').catch(() => null)}
    case 'memories': {
      const suffix = ['stories','annual'].includes(ctx.tab) ? '/'+ctx.tab : ''
      return {memoriesData: await read('/memories'+suffix).catch(() => ({}))}
    }
    case 'albums':
      return read('/album-lock/status').then(albumLockStatus => ({albumLockStatus})).catch(() => ({}))
    default:
      return {}
  }
}
