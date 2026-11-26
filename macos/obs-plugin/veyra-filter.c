// SPDX-License-Identifier: GPL-3.0-only
// Veyra Enhancement filter for OBS Studio 33.x on macOS (Apple Silicon / Metal & OpenGL).
// Upgraded port of linux/obs/veyra-filter.c:
//   source -> Bilateral Denoise -> 3D LUT -> Color Grade (Exp/Con/Sat/Vib/Temp/Shadows/Highlights)
//          -> FXAA -> Contrast-Adaptive Sharpen -> Optional Before/After Split -> output

#include <obs-module.h>
#include <graphics/graphics.h>
#include <util/dstr.h>

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "../../linux/obs/cube-parser.h"

OBS_DECLARE_MODULE()
OBS_MODULE_USE_DEFAULT_LOCALE("veyra-filter", "en-US")

#define VEYRA_FILTER_ID "veyra_filter"

struct veyra_filter {
	obs_source_t *context;

	gs_effect_t *effect;
	gs_eparam_t *param_grade;
	gs_eparam_t *param_tone;
	gs_eparam_t *param_texel;
	gs_eparam_t *param_split;
	gs_eparam_t *param_lut_enabled;
	gs_eparam_t *param_lut_amount;
	gs_eparam_t *param_lut_domain_min;
	gs_eparam_t *param_lut_domain_max;
	gs_eparam_t *param_lut_texture;
	gs_eparam_t *param_lut_size;

	gs_texture_t *lut;
	gs_texture_t *dummy_lut; /* 2^3 identity: lut3d is never left unbound on Metal/GL */
	char *lut_path;
	char *lut_loaded_path;
	int lut_size;
	float lut_domain_min[3];
	float lut_domain_max[3];

	bool fxaa;
	bool split_compare;
	float split_pos;
	float denoise;
	float exposure;
	float contrast;
	float saturation;
	float vibrance;
	float temperature;
	float shadows;
	float highlights;
	float sharpen;
	int lut_strength;
};

static void free_lut(struct veyra_filter *filter)
{
	if (filter->lut) {
		obs_enter_graphics();
		gs_voltexture_destroy(filter->lut);
		obs_leave_graphics();
		filter->lut = NULL;
	}
	bfree(filter->lut_loaded_path);
	filter->lut_loaded_path = NULL;
}

static void load_lut(struct veyra_filter *filter)
{
	if (!filter->lut_path || !*filter->lut_path) {
		free_lut(filter);
		return;
	}
	if (filter->lut_loaded_path && strcmp(filter->lut_loaded_path, filter->lut_path) == 0)
		return;

	struct cube_lut cube;
	if (!cube_parse(filter->lut_path, &cube)) {
		blog(LOG_WARNING, "[veyra] invalid LUT '%s'; disabling previous LUT", filter->lut_path);
		free_lut(filter);
		return;
	}

	obs_enter_graphics();
	if (filter->lut)
		gs_voltexture_destroy(filter->lut);
	const uint8_t *data = cube.rgba;
	filter->lut = gs_voltexture_create((uint32_t)cube.size, (uint32_t)cube.size,
					   (uint32_t)cube.size, GS_RGBA, 1, &data, 0);
	obs_leave_graphics();
	free(cube.rgba);

	if (!filter->lut) {
		blog(LOG_ERROR, "[veyra] volume texture creation failed for '%s'", filter->lut_path);
		/* forget the path so a later update retries instead of silently keeping no LUT */
		bfree(filter->lut_loaded_path);
		filter->lut_loaded_path = NULL;
		return;
	}

	filter->lut_size = cube.size;
	memcpy(filter->lut_domain_min, cube.domain_min, sizeof(cube.domain_min));
	memcpy(filter->lut_domain_max, cube.domain_max, sizeof(cube.domain_max));
	bfree(filter->lut_loaded_path);
	filter->lut_loaded_path = bstrdup(filter->lut_path);
	blog(LOG_INFO, "[veyra] LUT loaded: %d^3 from '%s'", cube.size, filter->lut_path);
}

static const char *veyra_filter_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("VeyraFilter");
}

static void veyra_filter_update(void *data, obs_data_t *settings)
{
	struct veyra_filter *filter = data;

	filter->fxaa = obs_data_get_bool(settings, "fxaa");
	filter->denoise = (float)obs_data_get_double(settings, "denoise");
	filter->exposure = (float)obs_data_get_double(settings, "exposure");
	filter->contrast = (float)obs_data_get_double(settings, "contrast");
	filter->saturation = (float)obs_data_get_double(settings, "saturation");
	filter->vibrance = (float)obs_data_get_double(settings, "vibrance");
	filter->temperature = (float)obs_data_get_double(settings, "temperature");
	filter->shadows = (float)obs_data_get_double(settings, "shadows");
	filter->highlights = (float)obs_data_get_double(settings, "highlights");
	filter->sharpen = (float)obs_data_get_double(settings, "sharpen");
	filter->lut_strength = (int)obs_data_get_int(settings, "lut_strength");
	filter->split_compare = obs_data_get_bool(settings, "split_compare");
	filter->split_pos = (float)obs_data_get_double(settings, "split_pos");

	bfree(filter->lut_path);
	const char *path = obs_data_get_string(settings, "lut_file");
	filter->lut_path = bstrdup(path ? path : "");
	load_lut(filter);
}

static void *veyra_filter_create(obs_data_t *settings, obs_source_t *context)
{
	struct veyra_filter *filter = bzalloc(sizeof(*filter));
	filter->context = context;
	filter->lut_domain_max[0] = filter->lut_domain_max[1] = filter->lut_domain_max[2] = 1.0f;

	char *path = obs_module_file("veyra.effect");
	char *error = NULL;
	obs_enter_graphics();
	filter->effect = gs_effect_create_from_file(path, &error);
	obs_leave_graphics();
	if (!filter->effect)
		blog(LOG_ERROR, "[veyra] effect load failed: %s", error ? error : "(no error text)");
	bfree(error);
	bfree(path);

	{
		/* 2x2x2 identity LUT, RGBA8, index = r + 2g + 4b */
		uint8_t ident[8 * 4];
		for (int i = 0; i < 8; i++) {
			ident[i * 4 + 0] = (i & 1) ? 255 : 0;
			ident[i * 4 + 1] = (i & 2) ? 255 : 0;
			ident[i * 4 + 2] = (i & 4) ? 255 : 0;
			ident[i * 4 + 3] = 255;
		}
		const uint8_t *ident_data = ident;
		obs_enter_graphics();
		filter->dummy_lut = gs_voltexture_create(2, 2, 2, GS_RGBA, 1, &ident_data, 0);
		obs_leave_graphics();
	}

	if (filter->effect) {
		filter->param_grade = gs_effect_get_param_by_name(filter->effect, "grade");
		filter->param_tone = gs_effect_get_param_by_name(filter->effect, "tone");
		filter->param_texel = gs_effect_get_param_by_name(filter->effect, "texel");
		filter->param_split = gs_effect_get_param_by_name(filter->effect, "splitCtrl");
		filter->param_lut_size = gs_effect_get_param_by_name(filter->effect, "lutSize");
		filter->param_lut_enabled = gs_effect_get_param_by_name(filter->effect, "lutEnabled");
		filter->param_lut_amount = gs_effect_get_param_by_name(filter->effect, "lutAmount");
		filter->param_lut_domain_min =
			gs_effect_get_param_by_name(filter->effect, "lutDomainMin");
		filter->param_lut_domain_max =
			gs_effect_get_param_by_name(filter->effect, "lutDomainMax");
		filter->param_lut_texture = gs_effect_get_param_by_name(filter->effect, "lut3d");
	}

	veyra_filter_update(filter, settings);
	return filter;
}

static void veyra_filter_destroy(void *data)
{
	struct veyra_filter *filter = data;
	free_lut(filter);
	obs_enter_graphics();
	if (filter->dummy_lut)
		gs_voltexture_destroy(filter->dummy_lut);
	if (filter->effect)
		gs_effect_destroy(filter->effect);
	obs_leave_graphics();
	filter->dummy_lut = NULL;
	filter->effect = NULL;
	bfree(filter->lut_path);
	bfree(filter);
}

static void veyra_filter_render(void *data, gs_effect_t *unused)
{
	struct veyra_filter *filter = data;
	obs_source_t *target = obs_filter_get_target(filter->context);

	UNUSED_PARAMETER(unused);

	if (!target || !filter->effect) {
		obs_source_skip_video_filter(filter->context);
		return;
	}

	const uint32_t width = obs_source_get_base_width(target);
	const uint32_t height = obs_source_get_base_height(target);
	if (!width || !height ||
	    !obs_source_process_filter_begin(filter->context, GS_RGBA, OBS_ALLOW_DIRECT_RENDERING)) {
		obs_source_skip_video_filter(filter->context);
		return;
	}

	struct vec4 grade;
	vec4_set(&grade, filter->exposure, filter->contrast, filter->saturation,
		 filter->fxaa ? 1.0f : 0.0f);
	gs_effect_set_vec4(filter->param_grade, &grade);

	struct vec4 tone;
	vec4_set(&tone, filter->vibrance, filter->temperature, filter->shadows, filter->highlights);
	gs_effect_set_vec4(filter->param_tone, &tone);

	struct vec4 texel;
	vec4_set(&texel, 1.0f / (float)width, 1.0f / (float)height, filter->sharpen, filter->denoise);
	gs_effect_set_vec4(filter->param_texel, &texel);

	struct vec4 split_ctrl;
	vec4_set(&split_ctrl, filter->split_compare ? 1.0f : 0.0f, filter->split_pos, 0.0f, 0.0f);
	gs_effect_set_vec4(filter->param_split, &split_ctrl);

	const bool lut_on = filter->lut != NULL && filter->lut_strength > 0;
	gs_effect_set_bool(filter->param_lut_enabled, lut_on);
	gs_effect_set_float(filter->param_lut_amount, (float)filter->lut_strength / 100.0f);
	/* Always bind every uniform/texture: stale or unbound params are undefined on Metal/GL. */
	gs_effect_set_float(filter->param_lut_size, lut_on ? (float)filter->lut_size : 2.0f);
	gs_effect_set_texture(filter->param_lut_texture, lut_on ? filter->lut : filter->dummy_lut);
	struct vec3 domain_min, domain_max;
	vec3_set(&domain_min, lut_on ? filter->lut_domain_min[0] : 0.0f,
		 lut_on ? filter->lut_domain_min[1] : 0.0f, lut_on ? filter->lut_domain_min[2] : 0.0f);
	vec3_set(&domain_max, lut_on ? filter->lut_domain_max[0] : 1.0f,
		 lut_on ? filter->lut_domain_max[1] : 1.0f, lut_on ? filter->lut_domain_max[2] : 1.0f);
	gs_effect_set_vec3(filter->param_lut_domain_min, &domain_min);
	gs_effect_set_vec3(filter->param_lut_domain_max, &domain_max);

	obs_source_process_filter_tech_end(filter->context, filter->effect, width, height, "Draw");
}

static void veyra_filter_defaults(obs_data_t *settings)
{
	obs_data_set_default_bool(settings, "fxaa", false);
	obs_data_set_default_double(settings, "denoise", 0.0);
	obs_data_set_default_double(settings, "exposure", 0.0);
	obs_data_set_default_double(settings, "contrast", 1.0);
	obs_data_set_default_double(settings, "saturation", 1.0);
	obs_data_set_default_double(settings, "vibrance", 0.0);
	obs_data_set_default_double(settings, "temperature", 0.0);
	obs_data_set_default_double(settings, "shadows", 0.0);
	obs_data_set_default_double(settings, "highlights", 0.0);
	obs_data_set_default_double(settings, "sharpen", 0.0);
	obs_data_set_default_string(settings, "lut_file", "");
	obs_data_set_default_int(settings, "lut_strength", 100);
	obs_data_set_default_bool(settings, "split_compare", false);
	obs_data_set_default_double(settings, "split_pos", 0.5);
}

static obs_properties_t *veyra_filter_properties(void *data)
{
	UNUSED_PARAMETER(data);

	obs_properties_t *props = obs_properties_create();
	obs_properties_set_flags(props, OBS_PROPERTIES_DEFER_UPDATE);

	obs_properties_add_bool(props, "fxaa", obs_module_text("FXAA"));
	obs_properties_add_float_slider(props, "denoise", obs_module_text("Denoise"), 0.0, 1.0, 0.02);
	obs_properties_add_float_slider(props, "sharpen", obs_module_text("Sharpen"), 0.0, 1.0, 0.02);

	obs_properties_add_float_slider(props, "exposure", obs_module_text("Exposure"), -2.0, 2.0, 0.05);
	obs_properties_add_float_slider(props, "contrast", obs_module_text("Contrast"), 0.5, 2.0, 0.01);
	obs_properties_add_float_slider(props, "saturation", obs_module_text("Saturation"), 0.0, 2.0, 0.01);
	obs_properties_add_float_slider(props, "vibrance", obs_module_text("Vibrance"), -1.0, 1.0, 0.02);
	obs_properties_add_float_slider(props, "temperature", obs_module_text("Temperature"), -1.0, 1.0, 0.02);
	obs_properties_add_float_slider(props, "shadows", obs_module_text("Shadows"), -1.0, 1.0, 0.02);
	obs_properties_add_float_slider(props, "highlights", obs_module_text("Highlights"), -1.0, 1.0, 0.02);

	obs_properties_add_path(props, "lut_file", obs_module_text("LutFile"), OBS_PATH_FILE,
				obs_module_text("LutFilter"), NULL);
	obs_properties_add_int_slider(props, "lut_strength", obs_module_text("LutStrength"), 0, 100, 1);

	obs_properties_add_bool(props, "split_compare", obs_module_text("SplitCompare"));
	obs_properties_add_float_slider(props, "split_pos", obs_module_text("SplitPos"), 0.05, 0.95, 0.01);
	return props;
}

struct obs_source_info veyra_filter_info = {
	.id = VEYRA_FILTER_ID,
	.type = OBS_SOURCE_TYPE_FILTER,
	.output_flags = OBS_SOURCE_VIDEO,
	.get_name = veyra_filter_name,
	.create = veyra_filter_create,
	.destroy = veyra_filter_destroy,
	.update = veyra_filter_update,
	.get_defaults = veyra_filter_defaults,
	.get_properties = veyra_filter_properties,
	.video_render = veyra_filter_render,
};

bool obs_module_load(void)
{
	obs_register_source(&veyra_filter_info);
	blog(LOG_INFO, "[veyra] macOS OBS filter registered (%s)", VEYRA_FILTER_ID);
	return true;
}
