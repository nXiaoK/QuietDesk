import { useId, type ComponentProps, type ReactNode } from "react"
import { useDesktop } from "@/lib/controller"
import { Input } from "@/components/ui/input"
import { Switch } from "@/components/ui/switch"

export function FieldError({ field, error }: { field: string; error?: string }) {
  const { failure } = useDesktop()
  const message = error || (failure?.field === field ? failure.message : "")
  return message ? <span role="alert" className="block text-xs font-medium text-destructive wrap-anywhere">{message}</span> : null
}

export function TextField({ label, field, value, onValue, hint, error, ...rest }: {
  label: string; field: string; value: string; onValue: (value: string) => void; hint?: string; error?: string
} & Omit<ComponentProps<typeof Input>, "value" | "onChange">) {
  const id = useId()
  const { failure } = useDesktop()
  return <div className="min-w-0 space-y-1.5">
    <label className="font-medium" htmlFor={id}>{label}</label>
    <Input id={id} value={value} aria-invalid={!!error || failure?.field === field} name={field} autoComplete="off"
      onChange={e => onValue(e.currentTarget.value)} {...rest} />
    {hint && <p className="hint">{hint}</p>}
    <FieldError field={field} error={error} />
  </div>
}

export function Toggle({ label, hint, checked, onChange, disabled }: {
  label: string; hint?: string; checked: boolean; onChange: (enabled: boolean) => void; disabled?: boolean
}) {
  const { pending } = useDesktop()
  const id = useId()
  return <div className="flex items-center justify-between gap-3">
    <div><label className="font-medium" htmlFor={id}>{label}</label>{hint && <p className="hint">{hint}</p>}</div>
    <Switch id={id} aria-label={label} checked={checked} disabled={disabled || pending} onCheckedChange={onChange} />
  </div>
}

export function Select({ label, field, value, onChange, children, disabled }: {
  label: string; field: string; value: string | number; onChange: (value: string) => void; children: ReactNode; disabled?: boolean
}) {
  const { failure } = useDesktop()
  const id = useId()
  return <div className="min-w-0 space-y-1">
    <label className="font-medium" htmlFor={id}>{label}</label>
    <select className="block h-9 w-full truncate rounded-md border bg-background px-2 aria-invalid:border-destructive"
      name={field} id={id} disabled={disabled} value={value} aria-invalid={failure?.field === field} onChange={e => onChange(e.currentTarget.value)}>
      {children}
    </select>
    <FieldError field={field} />
  </div>
}

export function Card({ title, hint, children, extra }: { title: string; hint?: string; children: ReactNode; extra?: ReactNode }) {
  return <section className="panel space-y-4 p-5">
    <div className="flex items-start justify-between gap-3">
      <div className="min-w-0"><h2 className="text-[15px] font-semibold wrap-anywhere">{title}</h2>
        {hint && <p className="hint mt-1 whitespace-pre-wrap wrap-anywhere">{hint}</p>}
      </div>
      {extra}
    </div>
    {children}
  </section>
}
