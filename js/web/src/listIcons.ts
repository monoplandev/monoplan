// The curated list icons and colours (`spec/data-model.md`, ListMeta
// `icon`). A list's icon is one register: `svg:<name>` or
// `svg:<name>:<colour>`, absent / empty for the default (`file`, no
// colour). Anything else (an emoji written before 2026-12-21, or a name
// or colour this build does not know) draws as the default.

import fileSvg from "./icons/list/file.svg?raw";
import folderSvg from "./icons/list/folder.svg?raw";
import airplaneSvg from "./icons/list/airplane.svg?raw";
import airpodsSvg from "./icons/list/airpods.svg?raw";
import albumSvg from "./icons/list/album.svg?raw";
import alertSvg from "./icons/list/alert.svg?raw";
import ambulanceSvg from "./icons/list/ambulance.svg?raw";
import americanFootballSvg from "./icons/list/american-football.svg?raw";
import appleFruitSvg from "./icons/list/apple-fruit.svg?raw";
import archiveSvg from "./icons/list/archive.svg?raw";
import audioTapeSvg from "./icons/list/audio-tape.svg?raw";
import babySvg from "./icons/list/baby.svg?raw";
import balloon2Svg from "./icons/list/balloon-2.svg?raw";
import basketSvg from "./icons/list/basket.svg?raw";
import basketballSvg from "./icons/list/basketball.svg?raw";
import bearSvg from "./icons/list/bear.svg?raw";
import beerSvg from "./icons/list/beer.svg?raw";
import birdSvg from "./icons/list/bird.svg?raw";
import birthday2Svg from "./icons/list/birthday-2.svg?raw";
import book4Svg from "./icons/list/book-4.svg?raw";
import bowl2Svg from "./icons/list/bowl-2.svg?raw";
import briefcaseSvg from "./icons/list/briefcase.svg?raw";
import cameraSvg from "./icons/list/camera.svg?raw";
import campfireSvg from "./icons/list/campfire.svg?raw";
import campgroundSvg from "./icons/list/campground.svg?raw";
import car2Svg from "./icons/list/car-2.svg?raw";
import cellphoneSvg from "./icons/list/cellphone.svg?raw";
import chartPie2Svg from "./icons/list/chart-pie-2.svg?raw";
import chefHatSvg from "./icons/list/chef-hat.svg?raw";
import chopsticksSvg from "./icons/list/chopsticks.svg?raw";
import clock2Svg from "./icons/list/clock-2.svg?raw";
import cloud2Svg from "./icons/list/cloud-2.svg?raw";
import deskLamp2Svg from "./icons/list/desk-lamp-2.svg?raw";
import documentSvg from "./icons/list/document.svg?raw";
import dogSvg from "./icons/list/dog.svg?raw";
import dressSvg from "./icons/list/dress.svg?raw";
import fishSvg from "./icons/list/fish.svg?raw";
import flag4Svg from "./icons/list/flag-4.svg?raw";
import flashSvg from "./icons/list/flash.svg?raw";
import flightTakeoffSvg from "./icons/list/flight-takeoff.svg?raw";
import friesSvg from "./icons/list/fries.svg?raw";
import game2Svg from "./icons/list/game-2.svg?raw";
import gamepadDirectionalSvg from "./icons/list/gamepad-directional.svg?raw";
import guitarSvg from "./icons/list/guitar.svg?raw";
import hamburgerSvg from "./icons/list/hamburger.svg?raw";
import hammer2Svg from "./icons/list/hammer-2.svg?raw";
import heavyRainSvg from "./icons/list/heavy-rain.svg?raw";
import helicopterSvg from "./icons/list/helicopter.svg?raw";
import hikingSvg from "./icons/list/hiking.svg?raw";
import home3Svg from "./icons/list/home-3.svg?raw";
import laptopSvg from "./icons/list/laptop.svg?raw";
import location2Svg from "./icons/list/location-2.svg?raw";
import mailSvg from "./icons/list/mail.svg?raw";
import mickeymouseSvg from "./icons/list/mickeymouse.svg?raw";
import mountainSvg from "./icons/list/mountain.svg?raw";
import musicSvg from "./icons/list/music.svg?raw";
import packageSvg from "./icons/list/package.svg?raw";
import paletteSvg from "./icons/list/palette.svg?raw";
import ridingSvg from "./icons/list/riding.svg?raw";
import snowboardingSvg from "./icons/list/snowboarding.svg?raw";
import snowmanSvg from "./icons/list/snowman.svg?raw";
import sunFogSvg from "./icons/list/sun-fog.svg?raw";
import telescope2Svg from "./icons/list/telescope-2.svg?raw";
import translate2Svg from "./icons/list/translate-2.svg?raw";
import treeSvg from "./icons/list/tree.svg?raw";
import tree3Svg from "./icons/list/tree-3.svg?raw";
import umbrella2Svg from "./icons/list/umbrella-2.svg?raw";
import videoCameraSvg from "./icons/list/video-camera.svg?raw";
import webSvg from "./icons/list/web.svg?raw";
import yinyangSvg from "./icons/list/yinyang.svg?raw";

/** In picker order: seven to a row. */
export const LIST_ICONS: readonly { name: string; svg: string }[] = [
  { name: "file", svg: fileSvg },
  { name: "folder", svg: folderSvg },
  { name: "airplane", svg: airplaneSvg },
  { name: "airpods", svg: airpodsSvg },
  { name: "album", svg: albumSvg },
  { name: "alert", svg: alertSvg },
  { name: "ambulance", svg: ambulanceSvg },
  { name: "american-football", svg: americanFootballSvg },
  { name: "apple-fruit", svg: appleFruitSvg },
  { name: "archive", svg: archiveSvg },
  { name: "audio-tape", svg: audioTapeSvg },
  { name: "baby", svg: babySvg },
  { name: "balloon-2", svg: balloon2Svg },
  { name: "basket", svg: basketSvg },
  { name: "basketball", svg: basketballSvg },
  { name: "bear", svg: bearSvg },
  { name: "beer", svg: beerSvg },
  { name: "bird", svg: birdSvg },
  { name: "birthday-2", svg: birthday2Svg },
  { name: "book-4", svg: book4Svg },
  { name: "bowl-2", svg: bowl2Svg },
  { name: "briefcase", svg: briefcaseSvg },
  { name: "camera", svg: cameraSvg },
  { name: "campfire", svg: campfireSvg },
  { name: "campground", svg: campgroundSvg },
  { name: "car-2", svg: car2Svg },
  { name: "cellphone", svg: cellphoneSvg },
  { name: "chart-pie-2", svg: chartPie2Svg },
  { name: "chef-hat", svg: chefHatSvg },
  { name: "chopsticks", svg: chopsticksSvg },
  { name: "clock-2", svg: clock2Svg },
  { name: "cloud-2", svg: cloud2Svg },
  { name: "desk-lamp-2", svg: deskLamp2Svg },
  { name: "document", svg: documentSvg },
  { name: "dog", svg: dogSvg },
  { name: "dress", svg: dressSvg },
  { name: "fish", svg: fishSvg },
  { name: "flag-4", svg: flag4Svg },
  { name: "flash", svg: flashSvg },
  { name: "flight-takeoff", svg: flightTakeoffSvg },
  { name: "fries", svg: friesSvg },
  { name: "game-2", svg: game2Svg },
  { name: "gamepad-directional", svg: gamepadDirectionalSvg },
  { name: "guitar", svg: guitarSvg },
  { name: "hamburger", svg: hamburgerSvg },
  { name: "hammer-2", svg: hammer2Svg },
  { name: "heavy-rain", svg: heavyRainSvg },
  { name: "helicopter", svg: helicopterSvg },
  { name: "hiking", svg: hikingSvg },
  { name: "home-3", svg: home3Svg },
  { name: "laptop", svg: laptopSvg },
  { name: "location-2", svg: location2Svg },
  { name: "mail", svg: mailSvg },
  { name: "mickeymouse", svg: mickeymouseSvg },
  { name: "mountain", svg: mountainSvg },
  { name: "music", svg: musicSvg },
  { name: "package", svg: packageSvg },
  { name: "palette", svg: paletteSvg },
  { name: "riding", svg: ridingSvg },
  { name: "snowboarding", svg: snowboardingSvg },
  { name: "snowman", svg: snowmanSvg },
  { name: "sun-fog", svg: sunFogSvg },
  { name: "telescope-2", svg: telescope2Svg },
  { name: "translate-2", svg: translate2Svg },
  { name: "tree", svg: treeSvg },
  { name: "tree-3", svg: tree3Svg },
  { name: "umbrella-2", svg: umbrella2Svg },
  { name: "video-camera", svg: videoCameraSvg },
  { name: "web", svg: webSvg },
  { name: "yinyang", svg: yinyangSvg },
];

/** The default icon: a list with no icon of its own. */
export const DEFAULT_LIST_ICON = "file";

/** Picker order; each is a colour token (`--list-<name>`). */
export const LIST_COLORS = ["red", "orange", "yellow", "green", "blue", "purple"] as const;
export type ListColor = (typeof LIST_COLORS)[number];

const PREFIX = "svg:";
const svgByName = new Map(LIST_ICONS.map((i) => [i.name, i.svg]));

export type ParsedListIcon = { name: string; color?: ListColor };

/** Read a stored icon. Unset, legacy or unknown values read as the
 *  default, so every list draws something. */
export function parseListIcon(stored: string | undefined): ParsedListIcon {
  if (!stored?.startsWith(PREFIX)) return { name: DEFAULT_LIST_ICON };
  const [name, color] = stored.slice(PREFIX.length).split(":");
  if (!name || !svgByName.has(name)) return { name: DEFAULT_LIST_ICON };
  return (LIST_COLORS as readonly string[]).includes(color ?? "")
    ? { name, color: color as ListColor }
    : { name };
}

/** The value to store; "" (which clears the register) for the default. */
export function encodeListIcon(icon: ParsedListIcon): string {
  if (icon.name === DEFAULT_LIST_ICON && !icon.color) return "";
  return `${PREFIX}${icon.name}${icon.color ? `:${icon.color}` : ""}`;
}

export const listIconSvg = (name: string): string =>
  svgByName.get(name) ?? svgByName.get(DEFAULT_LIST_ICON)!;

export const listColorVar = (color: ListColor): string => `var(--list-${color})`;
