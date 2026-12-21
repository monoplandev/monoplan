import type { JSX } from "@solidjs/web";

import { listColorVar, listIconSvg, parseListIcon } from "./listIcons.ts";

/** A list's glyph: its curated icon in its colour, or the default file
 *  icon. `fallback` replaces the default when the list has no icon of its
 *  own (the Inbox's archive / calendar mark in the list pickers). */
export function ListIcon(props: {
  icon: string | undefined;
  class?: string;
  fallback?: string;
}): JSX.Element {
  const parsed = () => parseListIcon(props.icon);
  return (
    <span
      class={props.class}
      aria-hidden="true"
      style={{ color: parsed().color ? listColorVar(parsed().color!) : undefined }}
      innerHTML={
        !props.icon && props.fallback ? props.fallback : listIconSvg(parsed().name)
      }
    />
  );
}
