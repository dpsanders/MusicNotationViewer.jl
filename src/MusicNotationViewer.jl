module MusicNotationViewer

using MusicNotation
using GLMakie
using JSON3

export open_viewer

# ── Pitch helpers ────────────────────────────────────────────────────

function _format_pitch(pos::Int, acc::AccidentalKind)
    names = ["E", "F", "G", "A", "B", "C", "D"]
    octave = 4 + fld(pos, 7)
    idx = mod(pos, 7)
    name = "$(names[idx + 1])$(octave)"
    acc == SHARP   && (name *= "#")
    acc == FLAT    && (name *= "b")
    acc == NATURAL && (name *= "♮")
    return name
end

function pitch_name(h::NoteHit)
    pos = if h.event isa NoteEvent
        h.event.pitch.position
    elseif h.event isa ChordEvent && !isempty(h.event.pitches)
        h.event.pitches[1].position
    else
        return "?"
    end
    acc = h.event isa NoteEvent ? h.event.pitch.accidental : NO_ACCIDENTAL
    _format_pitch(pos, acc)
end

function duration_name(h::NoteHit)
    dur = if h.event isa NoteEvent
        h.event.duration
    elseif h.event isa ChordEvent
        h.event.duration
    else
        return "?"
    end
    kind_names = Dict(WHOLE => "whole", HALF => "half", QUARTER => "quarter",
                      EIGHTH => "eighth", SIXTEENTH => "sixteenth")
    s = get(kind_names, dur.kind, "?")
    dur.dots > 0 && (s *= " dotted")
    return s
end

# ── Drag pitch computation ───────────────────────────────────────────

function compute_drag_pitch(mouse_y, y_offset, original_pos)
    continuous_pos = (mouse_y - y_offset) * 2.0
    nearest_pos = round(Int, continuous_pos)
    frac = continuous_pos - nearest_pos

    if nearest_pos == original_pos
        if frac > 0.15
            return (nearest_pos, SHARP)
        elseif frac < -0.15
            return (nearest_pos, FLAT)
        else
            return (nearest_pos, NO_ACCIDENTAL)
        end
    else
        return (nearest_pos, NO_ACCIDENTAL)
    end
end

# ── Glyph helpers ────────────────────────────────────────────────────

function notehead_glyph_str(event)
    dk = if event isa NoteEvent
        event.duration.kind
    elseif event isa ChordEvent
        event.duration.kind
    else
        QUARTER
    end
    return string(notehead_glyph(dk))
end

function accidental_glyph_str(acc::AccidentalKind)
    acc == SHARP   && return string(MusicNotation.GLYPH_ACCIDENTAL_SHARP)
    acc == FLAT    && return string(MusicNotation.GLYPH_ACCIDENTAL_FLAT)
    acc == NATURAL && return string(MusicNotation.GLYPH_ACCIDENTAL_NATURAL)
    return ""
end

# ── Nearest-hit search ───────────────────────────────────────────────

function find_nearest_hit(mx, my, hits; threshold=1.0)
    best_idx = nothing
    best_dist = Inf
    for (i, h) in enumerate(hits)
        d = sqrt((h.x - mx)^2 + (h.y - my)^2)
        if d < best_dist
            best_dist = d
            best_idx = i
        end
    end
    return best_dist < threshold ? best_idx : nothing
end

# ── Main viewer function ─────────────────────────────────────────────

"""
    open_viewer(score; page_layout=DEFAULT_PAGE, annotation_path=nothing)

Open an interactive GLMakie window for the given score.

Controls:
- Scroll wheel: zoom, Right-drag: pan
- Left-drag on note: change pitch (nudge up→sharp, down→flat, full move→diatonic)
- Left-click: select note
- 1/2/3/4: color selected note (red/blue/green/orange), 0: clear
- [/]: set practice region start/end, z: zoom to region
- Escape: clear selection/region, r: reset view, s: save annotations, q: quit
"""
function open_viewer(score::Score;
                     page_layout::PageLayout=DEFAULT_PAGE,
                     annotation_path::Union{String,Nothing}=nothing)

    # ── Render ────────────────────────────────────────────────────────
    fig, all_hits = render_score(score; page_layout)
    ax = content(fig[1, 1])
    deregister_interaction!(ax, :rectanglezoom)

    # ── State ─────────────────────────────────────────────────────────
    annotations = Dict{Tuple{Int,Int}, Symbol}()
    selected_idx = Ref{Union{Int,Nothing}}(nothing)
    region_start = Ref{Union{Int,Nothing}}(nothing)
    region_end   = Ref{Union{Int,Nothing}}(nothing)

    # Drag
    is_dragging = Ref(false)
    drag_hit_idx = Ref{Union{Int,Nothing}}(nothing)
    drag_start_mouse_y = Ref(0.0)
    drag_original_pos = Ref(0)
    drag_original_acc = Ref(NO_ACCIDENTAL)
    drag_y_offset = Ref(0.0)
    drag_moved = Ref(false)
    drag_current_pos = Ref(0)
    drag_current_acc = Ref(NO_ACCIDENTAL)

    # ── Overlays ──────────────────────────────────────────────────────

    # Selection: notehead glyph in yellow
    sel_nh_pos = Observable(Point2f[])
    sel_nh_text = Observable(String[])

    # Annotations
    ann_pos = Observable(Point2f[])
    ann_colors = Observable(RGBAf[])

    # Region
    region_points = Observable(Point2f[])
    region_visible = Observable(false)

    # Drag ghost
    drag_nh_pos = Observable(Point2f[])
    drag_nh_text = Observable(String[])
    drag_acc_pos = Observable(Point2f[])
    drag_acc_text = Observable(String[])

    color_map = Dict(
        :red    => RGBAf(1, 0, 0, 0.5),
        :blue   => RGBAf(0, 0, 1, 0.5),
        :green  => RGBAf(0, 0.7, 0, 0.5),
        :orange => RGBAf(1, 0.6, 0, 0.5),
    )

    function add_overlays!(ax)
        text!(ax, sel_nh_pos; text=sel_nh_text,
            font=MusicNotation.font_path(),
            fontsize=DATA_FONTSIZE, markerspace=:data,
            color=(:yellow, 0.7), align=(:center, :center), overdraw=true)

        scatter!(ax, ann_pos;
            color=ann_colors, markersize=1.0, markerspace=:data,
            marker=:circle, overdraw=true)

        poly!(ax, region_points;
            color=(:cyan, 0.15), strokecolor=(:cyan, 0.5), strokewidth=1,
            visible=region_visible)

        text!(ax, drag_nh_pos; text=drag_nh_text,
            font=MusicNotation.font_path(),
            fontsize=DATA_FONTSIZE, markerspace=:data,
            color=(:red, 0.8), align=(:center, :center))

        text!(ax, drag_acc_pos; text=drag_acc_text,
            font=MusicNotation.font_path(),
            fontsize=DATA_FONTSIZE, markerspace=:data,
            color=(:red, 0.8), align=(:left, :baseline))
    end

    add_overlays!(ax)

    # ── Overlay updaters ──────────────────────────────────────────────

    function update_selection!()
        idx = selected_idx[]
        if idx === nothing || idx > length(all_hits)
            sel_nh_pos[] = Point2f[]
            sel_nh_text[] = String[]
        else
            h = all_hits[idx]
            sel_nh_pos[] = [Point2f(h.x, h.y)]
            sel_nh_text[] = [notehead_glyph_str(h.event)]
        end
    end

    function update_annotations!()
        pts = Point2f[]
        cols = RGBAf[]
        for h in all_hits
            key = (h.measure_idx, h.event_idx)
            if haskey(annotations, key)
                push!(pts, Point2f(h.x, h.y))
                push!(cols, get(color_map, annotations[key], RGBAf(0.5, 0.5, 0.5, 0.5)))
            end
        end
        ann_pos[] = pts
        ann_colors[] = cols
    end

    function update_region!()
        rs = region_start[]
        re = region_end[]
        if rs !== nothing && re !== nothing &&
           rs <= length(all_hits) && re <= length(all_hits)
            h1 = all_hits[min(rs, re)]
            h2 = all_hits[max(rs, re)]
            pad = 1.0
            x1 = h1.x - pad; x2 = h2.x + pad
            y_lo = min(h1.y, h2.y) - 3.0
            y_hi = max(h1.y, h2.y) + 3.0
            region_points[] = Point2f[(x1, y_lo), (x2, y_lo), (x2, y_hi), (x1, y_hi)]
            region_visible[] = true
        else
            region_points[] = Point2f[]
            region_visible[] = false
        end
    end

    function update_drag_ghost!(x, new_y, acc, event)
        drag_nh_pos[] = [Point2f(x, new_y)]
        drag_nh_text[] = [notehead_glyph_str(event)]
        acc_str = accidental_glyph_str(acc)
        if !isempty(acc_str)
            nh_hw = MusicNotation.nh_width() / 2
            acc_w = MusicNotation.glyph_width("accidentalSharp")
            drag_acc_pos[] = [Point2f(x - nh_hw - acc_w - 0.2, new_y)]
            drag_acc_text[] = [acc_str]
        else
            drag_acc_pos[] = Point2f[]
            drag_acc_text[] = String[]
        end
    end

    function clear_drag_ghost!()
        drag_nh_pos[] = Point2f[]
        drag_nh_text[] = String[]
        drag_acc_pos[] = Point2f[]
        drag_acc_text[] = String[]
    end

    # ── Re-render ────────────────────────────────────────────────────
    # Must recompute systems each time because SystemLayout.event_list
    # holds copies — changing the score doesn't update them.

    cached_m = compute_metrics(fig, ax)

    function rerender!()
        rect = ax.finallimits[]
        xmin = rect.origin[1]
        xmax = rect.origin[1] + rect.widths[1]
        ymin = rect.origin[2]
        ymax = rect.origin[2] + rect.widths[2]

        empty!(ax)

        systems = break_into_systems(score.parts[1].measures, score; page_layout)
        y_offs = system_y_offsets(length(systems); page_layout)

        new_hits = NoteHit[]
        for (i, sys) in enumerate(systems)
            hits = render_system!(ax, sys, score, cached_m; y_offset=y_offs[i])
            append!(new_hits, hits)
        end

        if !isempty(score.title)
            title_y = page_layout.page_height - page_layout.top_margin / 2
            draw_title!(ax, score.title, page_layout.page_width / 2, title_y, cached_m)
        end
        part = score.parts[1]
        if !isempty(part.name)
            y_center = y_offs[1] + 2.0
            draw_part_name!(ax, part.name, page_layout.left_margin - 0.5, y_center, cached_m)
        end

        empty!(all_hits)
        append!(all_hits, new_hits)
        add_overlays!(ax)

        xlims!(ax, xmin, xmax)
        ylims!(ax, ymin, ymax)
        update_selection!()
        update_annotations!()
        update_region!()
    end

    # ── Commit drag ───────────────────────────────────────────────────

    function commit_drag!(new_pos::Int, new_acc::AccidentalKind)
        idx = drag_hit_idx[]
        idx === nothing && return
        h = all_hits[idx]
        h.event isa NoteEvent || return

        old = h.event
        new_pitch = StaffPitch(new_pos, new_acc)
        new_event = NoteEvent(new_pitch, old.duration;
            voice=old.voice, tie_start=old.tie_start, tie_end=old.tie_end,
            slur_start=old.slur_start, slur_end=old.slur_end)
        score.parts[1].measures[h.measure_idx].events[h.event_idx] = new_event
        println("Moved: m$(h.measure_idx) e$(h.event_idx) → $(_format_pitch(new_pos, new_acc))")
        clear_drag_ghost!()
        rerender!()
    end

    # ── Save/Load ─────────────────────────────────────────────────────

    ann_file = annotation_path !== nothing ? annotation_path :
               joinpath(tempdir(), "music_annotations.json")

    function save_annotations!()
        data = [Dict("measure" => k[1], "event" => k[2], "color" => string(v))
                for (k, v) in annotations]
        open(ann_file, "w") do io
            JSON3.pretty(io, Dict("score" => score.title, "annotations" => data))
        end
        println("Saved $(length(annotations)) annotations to $ann_file")
    end

    function load_annotations!()
        !isfile(ann_file) && return
        raw = JSON3.read(read(ann_file, String))
        for a in raw["annotations"]
            annotations[(a["measure"], a["event"])] = Symbol(a["color"])
        end
        println("Loaded $(length(annotations)) annotations")
        update_annotations!()
    end

    load_annotations!()

    # ── Store original limits ─────────────────────────────────────────
    orig_rect = ax.finallimits[]
    orig_xmin = orig_rect.origin[1]
    orig_xmax = orig_rect.origin[1] + orig_rect.widths[1]
    orig_ymin = orig_rect.origin[2]
    orig_ymax = orig_rect.origin[2] + orig_rect.widths[2]

    # ── Mouse handlers ────────────────────────────────────────────────

    on(events(fig).mousebutton) do event
        if event.action == Mouse.press && event.button == Mouse.left
            mp = mouseposition(ax)
            mx, my = mp[1], mp[2]
            idx = find_nearest_hit(mx, my, all_hits)

            if idx !== nothing
                h = all_hits[idx]
                if h.event isa NoteEvent
                    is_dragging[] = true
                    drag_hit_idx[] = idx
                    drag_start_mouse_y[] = my
                    drag_original_pos[] = h.event.pitch.position
                    drag_original_acc[] = h.event.pitch.accidental
                    drag_y_offset[] = h.y - h.event.pitch.position * 0.5
                    drag_moved[] = false
                    drag_current_pos[] = h.event.pitch.position
                    drag_current_acc[] = h.event.pitch.accidental
                end
                selected_idx[] = idx
                update_selection!()
            else
                selected_idx[] = nothing
                update_selection!()
            end
            return Consume(true)

        elseif event.action == Mouse.release && event.button == Mouse.left
            if is_dragging[]
                if drag_moved[]
                    commit_drag!(drag_current_pos[], drag_current_acc[])
                else
                    idx = drag_hit_idx[]
                    if idx !== nothing
                        h = all_hits[idx]
                        println("Selected: m$(h.measure_idx) e$(h.event_idx) — $(pitch_name(h)) $(duration_name(h))")
                    end
                end
                is_dragging[] = false
                drag_hit_idx[] = nothing
                drag_moved[] = false
                clear_drag_ghost!()
            end
            return Consume(true)
        end
        return Consume(false)
    end

    on(events(fig).mouseposition) do pos
        if is_dragging[] && drag_hit_idx[] !== nothing
            mp = mouseposition(ax)
            mx, my = mp[1], mp[2]
            if abs(my - drag_start_mouse_y[]) > 0.1
                drag_moved[] = true
            end
            if drag_moved[]
                h = all_hits[drag_hit_idx[]]
                new_pos, new_acc = compute_drag_pitch(my, drag_y_offset[], drag_original_pos[])
                drag_current_pos[] = new_pos
                drag_current_acc[] = new_acc
                new_y = new_pos * 0.5 + drag_y_offset[]
                update_drag_ghost!(h.x, new_y, new_acc, h.event)
                sel_nh_pos[] = [Point2f(h.x, new_y)]
            end
        end
        return Consume(false)
    end

    # ── Keyboard handlers ─────────────────────────────────────────────

    on(events(fig).keyboardbutton) do event
        event.action == Keyboard.press || return Consume(false)
        key = event.key

        key == Keyboard.q && (GLMakie.closeall(); return Consume(true))

        if key == Keyboard.r
            xlims!(ax, orig_xmin, orig_xmax)
            ylims!(ax, orig_ymin, orig_ymax)
            return Consume(true)
        end

        key == Keyboard.s && (save_annotations!(); return Consume(true))

        if key == Keyboard.escape
            selected_idx[] = nothing
            region_start[] = nothing
            region_end[] = nothing
            update_selection!()
            update_region!()
            return Consume(true)
        end

        idx = selected_idx[]
        if idx !== nothing && idx <= length(all_hits)
            h = all_hits[idx]
            mkey = (h.measure_idx, h.event_idx)

            if key == Keyboard._1
                annotations[mkey] = :red; update_annotations!()
                return Consume(true)
            elseif key == Keyboard._2
                annotations[mkey] = :blue; update_annotations!()
                return Consume(true)
            elseif key == Keyboard._3
                annotations[mkey] = :green; update_annotations!()
                return Consume(true)
            elseif key == Keyboard._4
                annotations[mkey] = :orange; update_annotations!()
                return Consume(true)
            elseif key == Keyboard._0
                delete!(annotations, mkey); update_annotations!()
                return Consume(true)
            end

            if key == Keyboard.left_bracket
                region_start[] = idx; update_region!()
                return Consume(true)
            end
            if key == Keyboard.right_bracket
                region_end[] = idx; update_region!()
                return Consume(true)
            end
        end

        if key == Keyboard.z
            rs = region_start[]
            re = region_end[]
            if rs !== nothing && re !== nothing &&
               rs <= length(all_hits) && re <= length(all_hits)
                h1 = all_hits[min(rs, re)]
                h2 = all_hits[max(rs, re)]
                pad = 3.0
                xlims!(ax, h1.x - pad, h2.x + pad)
                ylims!(ax, min(h1.y, h2.y) - 4.0, max(h1.y, h2.y) + 4.0)
                return Consume(true)
            end
        end

        return Consume(false)
    end

    # ── Display ───────────────────────────────────────────────────────

    println("\nInteractive viewer ready.")
    println("Controls: drag=pitch, click=select, 1-4=color, 0=clear, [/]=region, z=zoom, r=reset, s=save, q=quit")

    screen = display(GLMakie.Screen(), fig)
    try
        wait(screen)
    catch e
        if !(e isa TaskFailedException)
            rethrow()
        end
    end

    return fig
end

end # module
