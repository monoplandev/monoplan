import { onCleanup } from "solid-js";
import { nowMs } from "./format.tsx";
import calendarSvg from "./icons/calendar.svg?raw";
import checkSvg from "./icons/check.svg?raw";
import { useAppI18n } from "./i18n.tsx";
import { suggestionLabel } from "./whenSuggest.ts";

// A date suggestion (`whenSuggest.ts`): the date a phrase in the title
// resolved to, in a row of its own above the date field in the task
// surface (2026-11-25; it stood in the field's place before). It has
// the date input's anatomy (`WhenField`: the calendar glyph inset on
// the left, a 32px line of text in the surface's own font, controls
// inset on the right) and reads "Suggested: Fri 14 Nov 08:30" in
// orange, so it is never taken for a set date. Two answers at the right
// edge: a tick makes it the item's `when`, a ✕ drops it. A press on
// either leaves focus where it is (the title being typed).
export function WhenSuggestion(props: {
  when: string;
  onYes: () => void;
  onNo: () => void;
}) {
  const { m, locale } = useAppI18n();
  const label = () =>
    m().when.suggestion(
      suggestionLabel(props.when, nowMs(), locale(), {
        today: m().when.today,
        tomorrow: m().when.tomorrow,
      }),
    );
  // Native listeners, not Solid's delegated ones (as the `on:` bindings
  // they replace): attached in the refs, detached here since refs are
  // unowned.
  let answers: HTMLElement | undefined;
  let yes: HTMLElement | undefined;
  let no: HTMLElement | undefined;
  const keepFocus = (e: Event) => e.preventDefault();
  const onYes = () => props.onYes();
  const onNo = () => props.onNo();
  onCleanup(() => {
    answers?.removeEventListener("mousedown", keepFocus);
    yes?.removeEventListener("click", onYes);
    no?.removeEventListener("click", onNo);
  });
  return (
    <span class="task-dialog-when-anchor when-suggestion" role="group" aria-label={label()}>
      <span class="task-dialog-when-icon" aria-hidden="true" innerHTML={calendarSvg} />
      <span class="when-suggestion-label">{label()}</span>
      <span
        class="when-suggestion-answers"
        ref={(el) => {
          answers = el;
          el.addEventListener("mousedown", keepFocus);
        }}
      >
        <button
          type="button"
          class="icon-button when-suggestion-answer"
          data-answer="yes"
          tabindex={0}
          aria-label={m().when.suggestionYes}
          title={m().when.suggestionYes}
          ref={(el) => {
            yes = el;
            el.addEventListener("click", onYes);
          }}
          innerHTML={checkSvg}
        />
        <button
          type="button"
          class="icon-button when-suggestion-answer"
          data-answer="no"
          tabindex={0}
          aria-label={m().when.suggestionNo}
          title={m().when.suggestionNo}
          ref={(el) => {
            no = el;
            el.addEventListener("click", onNo);
          }}
        >
          ✕
        </button>
      </span>
    </span>
  );
}
