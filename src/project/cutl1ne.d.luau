-- Type definitions for cutl1ne project files, for luau-lsp.

-- A frame rate: a number such as 24 or 29.97, or an exact ratio such as "30000/1001".
type Fps = number | string

type Project = {
	-- Shown in the window title; defaults to the file name.
	name: string?,
	-- Frame size in pixels.
	width: number,
	height: number,
	fps: Fps,
	-- Media files by name. Relative paths are resolved against the project folder.
	media: { [string]: string }?,
}

declare cutl1ne: {
	-- The project file format version.
	format: string,
	-- Checks a project description and returns it; mistakes are reported on the calling line.
	project: (spec: Project) -> Project,
}
